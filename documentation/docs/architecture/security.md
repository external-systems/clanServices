# Security

## Hardened by default

Every namespace enforces Pod Security `baseline` unless its own label says
otherwise, and warns and audits `restricted` (owner decision O4, D78);
`kube-system` is exempt. The API server writes a rotated audit log at the
`Metadata` level on every server. RKE2's `profile = "cis"` is opt-in
(default `null`): `--profile=cis`, etcd as its own user, the kernel
parameters the kubelet then requires, the profile's default
NetworkPolicies. The suite `rke2-cis` boots it with one server and one
agent. Both distros encrypt Secrets at rest in etcd (rke2 by default, k3s
with `secrets-encryption: true`).

The firewall contract (SPEC.md §6.12): the API listens on the transport
only, public ports open only where a Service exposes them, mesh and BGP
traffic is restricted to expected peers, and mirror Services are reachable
only from GitOps namespaces (D30). The cluster ports open by source, from one
matrix (D76): the API to the members' node addresses and the cluster's
pod CIDRs, the rke2 supervisor and Cilium's health port to the members,
the kubelet to the servers (and to pods only with
`firewall.kubeletFromPods`), etcd to the servers; only on the fabric
links and the local pod links. The HAProxy fronts listen on loopback,
so no other host and no pod reaches them. A pod reaches the API on a
server and no other port of a node, and the cluster services trust no
link: not a fabric link, not Cilium's host links. The cluster's pod and Service addresses are reached only over the
fabric links, the pod links and declared inside links (the table
`inet kube-<instance>`, D74). VM tests assert positive connectivity *and*
negative exposure (`<distro>-single`: an outside host reaches no cluster
port, a pod no other host port; `<distro>-hostile`: an outsider, a fabric
leaf outside the cluster, a pod and a local user attack the cluster, and
every verdict has a positive control).

Pods refuse the outside (D78). One clusterwide Cilium policy,
`clan-outside-to-pods`, drops every new connection from Cilium's `world`
(no member, no pod of the cluster, no ClusterMesh peer) to a pod that is
not labelled `clan.lol/outside=allow`, itself or through its namespace.
nftables cannot be that guard: on a link that is a Cilium device, eBPF
hands a packet to a local pod before netfilter sees it. A fabric member
outside the cluster and a host of a router zone with `fabric = true` are
`world` too.

Service fronts answer by source (D78). Cilium enforces a Service's
`loadBalancerSourceRanges` on every front, its NodePort included
(`bpf-lb-source-range-all-types`). Admission policies refuse a Service
that would answer every source (type NodePort, `externalIPs`, a range
outside the members, the pods, a router's fabric zones on the cluster's
fabric and `nodePorts.allowedSources`) and give a
LoadBalancer Service without ranges the members and the pods. Exposing a
workload to an outside source takes both: the source in the Service's
ranges and the pods labelled. The ClusterMesh API Service carries the
mesh members' ranges on every exposure mode.

Both join tokens carry the CA pin (`K10<root hash>::…`, D78): a joining
node verifies the servers' CA before it sends its secret. A server with
data refuses a server token var that changed since its last start.

A machine holds only the secrets its role reads: an agent has the agent
token and the HAProxy health-check certificate, never the server token or
the ClusterMesh keys (`<distro>-join`).

## Secrets planes (D35)

One rule of thumb: **if Kubernetes or GitOps can rotate or serve it, clan
vars does not store it** — unless clan is the issuer.

- **Bootstrap plane (clan vars)** — cluster CAs, join tokens, admin
  kubeconfigs, per-cluster read-only kubeconfigs (D38), ClusterMesh CA and
  certs, HAProxy health-check material, and the `gitops-hub` control-domain
  identities (D43).
- **Application plane (GitOps-owned)** — everything else, Sealed-Secrets
  sealing keys included. Sealed Secrets is wholly day-2, keys included;
  custody is the operator's GitOps repo, never clan vars. See the
  [Day-2 GitOps guide](../guides/day-2-gitops.md).

An eval lint rejects clan vars generators declared for application-plane
secrets, so plane violations fail before anything deploys.

The read-only credential (D38) has a hard line: its ClusterRole
`cluster-readonly` is the built-in aggregated `view` role plus explicit
cluster-scoped reads, and it **never** includes `secrets` in any apiGroup
and never a write verb — renderer-fixed and VM-proven (positive and
negative). Read-only is not harmless, though: ConfigMaps, pod specs and env
values, and pod logs are deliberately visible and can carry sensitive data.
Hand read-only kubeconfigs out accordingly.

Public certificates are readable as public values; private material is
referenced by deployed paths only and never enters the Nix store. The full
workflow is in [Secrets](../guides/secrets.md).

## PKI and rotation (SPEC.md §6.10)

Leaf certificates follow upstream defaults: 365-day lifetime, renewed at
startup, with manual rotation via `rke2 certificate rotate` /
`k3s certificate rotate` (kubeadm: `kubeadm certs renew`). There is no
blanket 100-year leaf default; a long-lived offline root is an explicit,
documented risk decision.

CA rotation is staged (staging directory + `rotate-ca`): rotating to the
same root can be non-disruptive; rotating to a new root is disruptive —
tokens, kubeconfigs, and restarts. Service-account signing keys are
append/retain. RKE2 PKI sync is non-destructive: it installs the vars CAs
before a server's first start only. A later, different set is staged in
`/var/lib/rancher/rke2/server/tls-staged` for
`rke2 certificate rotate-ca --path=…`, never copied into the live TLS
directory: rke2 refuses to start on a CA set newer than its datastore.
k3s uses init-only seeding plus native replication.

Client-identity certs — the `gitops-hub` identities (D43), the read-only
credential (D38) and the admin kubeconfig (`system:masters`) — are 365-day
vars-signed certificates: regenerate via vars (plus a secret-sync re-apply
where one exists); clusters are untouched because the CA is unchanged. The
HAProxy health-check certificate, the ClusterMesh leaves and the CAs keep
long lives: each sits on every node and would expire everywhere on one day.
Every certificate serial is random.

Deleting an instance from the inventory does **not** garbage-collect a
cluster. Cordon/drain, Node deletion, etcd member removal, mesh cleanup, and
hub kubeconfig/ClusterRoleBinding removal are documented runbooks.
Disruptive changes — pools, CIDRs, ids, CA roots, mesh membership — are
reviewed operational changes, not incidental edits.

## Airgap

Airgap-ready is the tested default. Every artifact is pinned by the artifact
flake and local at boot; there is one explicit opt-out switch for
non-airgap operation, and overrides are complete replacement sets or
additive lists — no partial drift. See [Airgap operation](../guides/airgap.md).
