# monitoring

The first consumer of the `host_service` export
(`specs/host-services.md` §8, §9). The service code, its eval tests and
the `monitoring` suite live in `services/monitoring/`.

Prometheus, Alertmanager and Grafana on one machine, node exporters on
every machine to watch. Design: `specs/host-services.md` §9.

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
| `target` | the node exporter | the machine's fabric loopback, both families: 9100 |

The server scrapes the node exporter on every target and on every node
of `clusters`, and every other `hostPorts` entry (Cilium's 9962 by
default) on every node of `clusters` (job `host-<port>`). One server
per machine (an eval error otherwise).

Every machine of the service holds a `routed-fabric` role. Put the
server on a fabric member that is no cluster node when least privilege
matters.

## What is open

Everything is closed until a row names it.

| Opening | Who renders it |
|---|---|
| The node exporter of a target, for the servers | the target itself, on the fabric links |
| `hostPorts` (9100, 9962) on the nodes of `clusters`, for the server | the kube services, from the server's `host_service` export |
| The remote-write port, for the pods of `clusters` | the fabric (on a member) or the kube services (on a node): the clusters' pod CIDRs |
| Which pods may push | a namespace label: `clan.lol/to-remote-write=allow`. Every other namespace is refused in the cluster |

Grafana and Alertmanager have no row: reach them through an SSH tunnel
to the server, or add a row of your own for named clients.

## Pods push (the default)

The server holds no cluster credential. An agent in the cluster reads
the pods and writes to the server. It is day 2, GitOps-owned. A
reference:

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

Grafana's admin password and secret key are clan vars of the instance
(`monitoring-<instance>-grafana`).

## Not built

Two servers for one cluster.
