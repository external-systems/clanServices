# monitoring

Prometheus, Alertmanager and Grafana on one machine, exporters on every
machine to watch. Design: `specs/host-services.md` §9, tiers in §9.5
(D97).

```nix
inventory.instances.monitoring = {
  module.name = "monitoring";
  roles.server.machines.mon.settings = {
    clusters = ["k3s"];
    tailnetAddress = {
      ipv4 = "10.90.0.1";
      ipv6 = "fd00:90::1";
    };
  };
  roles.target.tags.servers = {};
};
```

## Roles

| Role | Runs | Listens on |
|---|---|---|
| `server` | Prometheus, Alertmanager, Grafana, the push front (nginx and one vmagent per cluster), the alert rules | its `tailnetAddress`: Grafana (3000) and the push port (9201) for the tailnet; Prometheus (9090) and Alertmanager (9093) for the machine itself |
| `target` | the node (9100), FRR (9342) and systemd (9558) exporters; the clan state probe | the machine's tailnet IPv4 address |

- Exactly one server per instance. No HA: two servers are an eval
  error.
- A machine is the server of at most one instance and a target of at
  most one instance.
- Every machine of the instance is a client of the clan's `headscale`, and
  so are the clusters' nodes (`network.tailnet`). Put the server on a
  machine that is no cluster node when least privilege matters.
- Alertmanager runs alone: its cluster port (9094) is off.

## What is scraped, what pushes

The rule: what Nix deploys is scraped. What GitOps deploys on day 2
pushes (below).

**Tier A: no credential.**

| Job | Port | Read on |
|---|---|---|
| `node` | 9100 | every target |
| `frr` | 9342 (BGP and BFD; the OSPF collector is off) | every target |
| `systemd` | 9558 (services and timers only) | every target |
| `<cluster>-cilium-agent` | 9962 | every node of `clusters` |
| `<cluster>-cilium-operator` | 9963 | every node of `clusters` |
| `<cluster>-cilium-envoy` | 9964 | every node of `clusters` |
| `<cluster>-hubble` | 9965 (workload labels only) | every node of `clusters` |
| `<cluster>-etcd` | 2381 | every server of `clusters` |

The port list is fixed. etcd's metrics bind loopback and the node's
tailnet addresses.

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

K3s is one process, so its kubelet answers with the API server's metrics
too, and the other way round. The server drops the second copy and the
largest histograms nobody reads here (D295).

## How long it keeps them

7 days (`retention`), and at most 5 GB (`retentionSize`): over that, the
oldest samples go first.

## Logs

`logs.enable = true` on the server (it needs `tailnetAddress`) keeps the
logs too:

- **What:** the journal of every target, and on a cluster's node the
  output of every pod. Three days (`logs.retention`).
- **Where to read:** Grafana, the dashboard **Logs** (search, errors, by
  machine), or **Explore** with the source Loki.
- **How it gets there:** Fluent Bit on the target finds the server by
  its tag and writes to port 3101. That port takes writes only, from the
  targets only. Loki has no login, so it answers on the server itself
  and nowhere else.
- **The disk:** Loki has no limit for it. `logs.rate` (256 KiB of text
  per second, all machines together) is one: a line past it waits on its
  machine, and the alert `DiskAlmostFull` watches the rest.
- **The server is away:** each machine keeps up to 256 MB on its disk
  and sends it later. Lost lines raise `LogsLost`.
- **Secrets:** what a program writes to its log is then on the server
  too, and everybody with a login to Grafana reads it.

Labels are few on purpose: `job` (`journal` or `pods`), `machine`,
`unit`, `namespace`, `container`. The pod, the level and the program are
metadata: `{job="journal"} | level="error"`.

| Question | Query |
|---|---|
| Who logged in over SSH | `{job="journal"} \|= "Accepted publickey"` |
| Whom CrowdSec banned | `{unit="ingress-crowdsec.service"} \|= "ban on"` |
| One pod | `{job="pods",namespace="shop"} \| pod="web-0"` |

## Dashboards

Grafana starts on **Overview**. The menu "Dashboards" has the others:
**Servers**, **Network** (BGP, BFD, who holds the public addresses, the
tailnet), and with a watched cluster **Kubernetes**, **Cilium** and
**etcd**; with `logs.enable` also **Logs**. They are made in `dashboards.nix` and cannot be changed in
Grafana: save a copy there. Grafana's plugins come from Nix: it installs
none by itself; add one with `services.grafana.declarativePlugins`. `grafana.dashboards = false` leaves them out.

## Grafana by name

Over the tailnet, with a certificate browsers know, and no login to type:

```nix
roles.server.machines.mon.settings.grafana.https = {
  hostname = "grafana.tail.infra.example.org";
  roles = { super-admin = "Admin"; developer = "Viewer"; };   # groups of `people`
};
# the name, on the headscale server
names.grafana = ["mon"];
# on `mon`
security.acme = { acceptTerms = true; defaults.email = "admin@example.org"; };
```

- **Who you are** is the owner of your device: nginx asks the machine's own
  tailscaled (`services.nginx.tailscaleAuth`) and tells Grafana. The role
  comes from the person's group. A person without a role and every tagged
  machine get 403.
- **Where it answers:** port 443 of the machine's tailnet addresses. nginx
  listens on the declared addresses only, and no port opens on the public
  link; the certificate needs none, it comes by DNS-01. Another web server
  may have 443 on the other addresses. Port 3000 is closed.
- **Nobody fakes the header:** Grafana listens on a socket only nginx and
  root may open, so a user of the machine cannot send it either.
- **Token:** `clan vars generate mon` asks for what the DNS provider reads,
  for Cloudflare `CLOUDFLARE_DNS_API_TOKEN=...`, a token that edits the DNS
  of that one zone.
- **When nginx or the helper fails**, Grafana's own `admin` login is left,
  for who is root on the machine:
  `ssh -N -L 3000:/run/grafana/grafana.sock root@mon`, then
  <http://localhost:3000>.

A `Viewer` reads every dashboard and the logs. An `Editor` also makes alert
contact points, and with them the server sends requests where the editor says.

## What is open

Everything is closed until a row names it.

| Opening | Who renders it |
|---|---|
| The exporters of a target (9100, 9342, 9558), for the server | the target itself and Headscale's policy, by tag |
| Tier A ports (9962 to 9965; 2381 on servers) on the nodes of `clusters`, for the server | the kube services, from the server's `host_service` export |
| Tier B ports (10250 on every node; the API port on servers), for the server | the kube services, when the export says `kubeMetrics` |
| The push port (9201), for the pods of `clusters`. Never Prometheus's port | Headscale's policy and the server itself: the clusters' pod CIDRs |
| The logs' port (3101) of the server, for the targets | the server: a table of its own with the targets' tailnet addresses |
| Fluent Bit's own metrics (2020), for the server | the target, like its exporters |
| Which pods may push | a namespace label: `clan.lol/to-remote-write=allow`. Every other namespace is refused in the cluster |

Prometheus and Alertmanager have no row: reach them through an SSH
tunnel to the server.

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
    scrape_configs:
      - job_name: pods
        kubernetes_sd_configs: [{role: pod}]
        relabel_configs:
          - source_labels: [__meta_kubernetes_pod_annotation_prometheus_io_scrape]
            action: keep
            regex: "true"
    remote_write:
      - url: http://<the server's tailnetAddress>:9201/api/v1/write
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

An outage of the server or the tailnet loses nothing: the agent replays,
and the push front buffers an outage of Prometheus on disk.

## The push front

Pods never reach Prometheus. They write to the push port, 9201:

- Only `POST /api/v1/write` passes. Every other path and method gets
  403: a pod cannot query, list series or read `/federate`.
- The front knows the cluster by the pod's own source address (the
  clusters' pod CIDRs) and sets the `cluster` label itself. A label the
  agent sets is overwritten: a cluster cannot write as another one.
- Limits per cluster: `push.maxSeries` series per hour and per day
  (100 000), `push.maxBodySize` per request (16m), `push.rate`
  requests a second (50, burst 200). Over a limit the data is dropped
  and counted, the server stays up.

## Alerts

`defaultRules` (on) loads a minimal rule set: a target down, a BGP
session down, a guard lockdown, a source filter missing, Cilium drift
(`CILIUM DRIFT` in a node's journal), a stale probe, a disk that is
nearly full and lost log lines. Every target runs the clan state probe
every 30 s; the node exporter serves what it saw (`clan_*` series).

One receiver, a webhook:

```nix
roles.server.machines.mon.settings.alertmanager.webhook.urlFile =
  "/run/secrets/vars/alert-webhook/url";   # a clan var; or `url` for a plain one
```

Without one the alerts show in Alertmanager and go nowhere. More rules:
`ruleFiles`.

## Secrets

- Grafana's admin password and secret key: clan vars of the instance
  (`monitoring-<instance>-grafana`).
- With `grafana.https`: the DNS provider's token
  (`monitoring-<instance>-acme-dns`), asked for once.
- Tier B, per watched cluster: the client certificate, its key and the
  cluster's server CA (`monitoring-<instance>-kube-<cluster>`, from the
  cluster's `kube-pki-<cluster>`). Valid 365 days. Renew with
  `clan vars generate --regenerate --generator
  monitoring-<instance>-kube-<cluster>` and a deploy.

## Not built

- Two servers for one instance (HA).
- A scrape of a pod: pods push.
