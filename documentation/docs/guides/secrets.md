# Secrets

One plane, one rule of thumb: **if Kubernetes or GitOps can rotate or serve
it, clan vars does not store it** — unless clan is the issuer, in which case
vars is the only declarative source (D35).

## Bootstrap plane — clan vars

Clan vars own the secrets a cluster needs to exist and be reached — nothing
else:

- cluster CAs and join tokens
- admin kubeconfigs, and one for each name in `developers`
- ClusterMesh CA and certificates
- the Hubble CA (one per mesh group) and each cluster's Hubble
  certificates
- HAProxy health-check material
- planned: per-cluster read-only kubeconfigs (D38)

Private material is referenced by deployed paths only — never in the Nix
store. Public certificates are readable as public values.

Generate machine secrets with `clan vars generate <machine>` after changing
membership, as usual. An eval lint that rejects clan vars generators
declared for application-plane secrets (D35) is planned.

!!! note "Sealing keys are not clan vars"
    Sealed Secrets is wholly day-2, **keys included**. The sealing keypair
    history lives in your own custody (see the
    [Day-2 GitOps guide](day-2-gitops.md)), not in clan vars.

### Read-only kubeconfigs for AI agents (D38)

!!! warning "Status: planned (D38)"
    Decided, not built. No `cluster-readonly-<instance>` generator exists.

Every cluster mints a read-only, no-secrets identity
(CN=`readonly-<instance>`, O=`cluster-readers`) whose kubeconfig deploys
alongside the admin kubeconfig on server machines. To hand one to an AI
agent operating outside the cluster, run
`clan vars get <machine> <generator>` for the cluster's
`cluster-readonly-<instance>` generator and pass the kubeconfig to the
agent. It can list and read everything except Secrets — the hard line — but
ConfigMaps, pod specs/env, and logs remain visible, so treat it as sensitive
anyway. On a hub, each spoke's read-only kubeconfig is also available
in-cluster as Secret `kubeconfig-readonly` in `gitops-spoke-<spoke>`.

### No control domain (D43)

The hub and spoke control domain and its `gitops-hub` identities are out
of scope: nothing is in code (D43). Cilium and the guards stay Nix-owned
on every cluster.

## Application plane — your GitOps repos

Everything in-cluster that an application or operator consumes — external-dns
provider keys, tenant secrets, Sealed-Secrets sealing keys — lives in your
GitOps repos, typically as Sealed Secrets. None of it is clan vars
generators. The recipes are in the [Day-2 GitOps guide](day-2-gitops.md).

## Certificate rotation runbooks

- **Leaf certificates** — 365-day upstream lifetime, renewed at startup;
  manual rotation with `rke2 certificate rotate` / `k3s certificate rotate`
  (kubeadm: `kubeadm certs renew`). No blanket 100-year leaf default.
- **CA rotation** — staged directory plus `rotate-ca`. Rotating to the same
  root can be non-disruptive; rotating to a new root is disruptive — tokens,
  kubeconfigs, and restarts. Service-account signing keys are append/retain.
  On rke2 a regenerated `kube-pki` set is never copied into a running
  server: the sync unit stages it in
  `/var/lib/rancher/rke2/server/tls-staged` and logs that it differs; rotate
  with `rke2 certificate rotate-ca --path=/var/lib/rancher/rke2/server/tls-staged`.
- **Admin kubeconfig** — a client certificate valid ten years (D304), or until
  the cluster's CA ends, if that is sooner. Its user is
  `clan-admin-<random>`, new at every generation, and it is **not** in
  `system:masters`: the bundle's ClusterRoleBinding `clan-cluster-admin`
  binds `cluster-admin` to that one user (B12). So it can be revoked.
  Renew or revoke: on a branch, the owner runs
  `clan vars generate --regenerate --generator kube-admin-kubeconfig-<instance>`
  (a developer's: `kube-developer-<name>-<instance>`), commits the vars, and deploys the servers (the `clusterInit` server
  last: its apply moves the binding to the new user, and the old
  certificate loses its rights). Same CA, so the cluster is untouched.
  Every server's guards unit logs `ADMIN CERTIFICATE EXPIRES` 30 days
  ahead; `openssl x509 -enddate` on the decoded
  `client-certificate-data` shows the date.
- **Hubble** — one CA per mesh group (`kube-hubble-ca-<group>`) and per
  cluster (`kube-hubble-<instance>`) the agents' server certificate,
  Relay's client and server certificates and the UI's client
  certificate. Relay serves mutual TLS on port 443 (R5): a `hubble` CLI
  that talks to it needs a client certificate signed by the group's
  Hubble CA. 3650 days, like the mesh leaves.
- **HAProxy health check, ClusterMesh leaves, CAs** — long lives (3650 days,
  CAs 3700/7300) on purpose: each is on every node or peer and would expire
  everywhere on one day. A regenerated ClusterMesh leaf set re-runs the mesh
  secrets unit on deploy.
- **Read-only client identity** — planned (D38).
- **ClusterMesh CA** — a separate two-phase CA-bundle design; blind
  regeneration is unsupported.
- **Node/cluster removal** — inventory deletion does not garbage-collect:
  cordon/drain, delete the Node objects, remove etcd members and clean up
  mesh peering.
