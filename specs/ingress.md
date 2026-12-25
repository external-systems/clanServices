# ingress: the public front door on entry machines

The design of the `ingress` clan service (D182 to D191).

- Status: `planned`. No code, no suite. Parts were tried by hand on a
  real provider (field test 2026-12-24); §12 says which.
- Decisions D182 to D191 (`specs/decisions.md`): what the owner
  settled on 2026-12-24.
- A line marked *(to prove)* names the suite or field check it waits
  for. A line marked *(not verified)* is a claim nobody checked against
  upstream documentation or a machine.
- Nothing here is fixed (owner, 2026-12-23): a rule that a probe or a
  suite disproves is replaced, in a new decision row that names the
  evidence.
- "Field test 2026-12-24" is one run by hand on a Hetzner Cloud
  project: three 16-vCPU cluster nodes and a 2-vCPU entry machine. Its
  record lives in the owner's private infra clan, not here.
- Upstream facts are cited with their page in §13.

## 1. Goals and non-goals

`ingress` is a companion of the kube services (`k3s`, `rke2`): the
public front door, run as host services on entry machines.

| Goal | How |
| --- | --- |
| A public site keeps one stable address | The instance listens on addresses that `floating-ip` or netif makes arrive (§5) |
| HTTP, HTTP/2, HTTP/3, gRPC, TLS passthrough | One Traefik process per instance (§3) |
| Any layer-4 Service made at run time gets its own public IPv6 address | Jool, opt-in (§8) |
| Kubernetes, systemd and Docker backends behind one door | Kubernetes providers, and one export for everything else (§7) |
| The blast radius is a choice | 0 to n instances, each with its own scope, addresses, token and log (§3) |
| Bad clients are dropped before any service sees them | CrowdSec, one per machine, ahead of everything (§9) |
| Certificates need no state on an entry machine | cert-manager in the cluster issues, Traefik reads (§6) |

When to use which (D182):

| Where | Service |
| --- | --- |
| A cloud site where the provider routes a floating address to exactly one server | `ingress` (the default there) |
| Bare metal and on-prem with real BGP, or a need for the client's address on any protocol | `edge` (`specs/edge-ecmp.md`) |
| A heavy or address-sensitive layer-4 Service on a cloud site | the bypass path (§10): a floating IPv4 on the pod's own node |

Non-goals:

- No change to `edge`. Both may serve one cluster, on different
  addresses.
- No in-cluster proxy. Traefik is a host service. Envoy Gateway and
  any other in-cluster controller stay day-2.
- No DNS records. They are the infra clans' (§5.4).
- No application object: a Gateway, a route, a Certificate and an
  Issuer are written by whoever owns the site (GitOps), never by Nix.
- No site-to-site traffic. That is the role `gateway` of `site`
  (`specs/site.md` §5). It may share the machine.
- No machine egress NAT64. D149 stands: every machine is dual-stack
  (§8 says what Jool is here).

## 2. Words

| Word | Meaning |
| --- | --- |
| Entry machine | A machine that takes public traffic for an instance. It may be a cluster node or not |
| Instance | One clan instance of `ingress`: one Traefik process per entry machine, with its own addresses, token, routes and log |
| Scope | What an instance may read in the cluster: named namespaces, or the whole cluster |
| Shard | One of the 1 to n entry machines of an instance |
| Entry point | A Traefik listener: an address, a port, TCP or UDP. Static: a restart to add one |
| Backend | A host service on any clan machine that asks to be fronted, by export (§7) |
| The pool | A private LB-IPAM pool of the cluster whose addresses Jool maps into IPv6 (§8) |
| The lock | The nftables rule that lets only the pool's slice of Jool's /96 through |
| Bypass path | A public Service that does not pass an entry machine (§10) |

## 3. Roles and the instance model

| Role | A machine that | Exports |
| --- | --- | --- |
| `entry` | runs the instance's Traefik and takes its public traffic | `ingress` |
| `backend` | runs host services that an instance fronts. It reads its own machine's `ingress_backend` exports and renders the machine's side (§7.3) | nothing |

- 0 to n instances per clan, per cluster and per machine (D183).
- An instance reads at most one cluster (`cluster`), or none: an
  instance with only host backends needs no Kubernetes.
- An instance has 1 to n entry machines. Every one runs the same
  configuration. Who gets the traffic is decided by where the
  addresses arrive (§5), not by `ingress`.
- Several instances share one machine when their addresses differ
  (§5.2). Everything global is named by the instance: the unit
  `ingress-<instance>`, its user, its state directory, its log, its
  vars, its nftables sets.
- What is per machine, not per instance (one of each, whatever the
  number of instances): CrowdSec and its bouncer (§9), Jool per
  cluster (§8), the loopback front of a cluster's API (§6.3).

The two instances the owner named:

| | `cloudflare` | a generic instance |
| --- | --- | --- |
| Scope | the whole cluster | the whole cluster, or some namespaces |
| Families | IPv6 only | IPv4 and IPv6 |
| Who connects | the CDN's proxy only (`sources`) | anyone |
| TLS toward the client | mutual: Traefik requires and verifies the CDN's client certificate | plain server TLS |
| The client's address | from the CDN's header, trusted only from the CDN's ranges (`trustedProxies`) | the packet's source |
| HTTP/3 | off: the CDN does not speak it to an origin (§13) | on |

How an instance finds its own objects in a cluster that several
instances read (§13, Traefik 3.8):

| Provider | The selector | Default here |
| --- | --- | --- |
| Gateway API | `gatewayClass` (one GatewayClass name), `gateways` (named Gateways), `namespaces` | GatewayClass `ingress-<instance>` |
| Kubernetes Ingress | `ingressClass`, `namespaces`, `labelSelector` | off; IngressClass `ingress-<instance>` when on |
| Traefik CRD | `ingressClass` (the value of `spec.ingressClassName` or the old annotation), `labelSelector` (every Traefik object must match), `namespaces` | class `ingress-<instance>` |

- Every Traefik instance has the same Gateway controller name
  (`traefik.io/gateway-controller`); the GatewayClass name is what
  tells two instances apart *(to prove: `ingress-instances`)*.
- A Gateway listener is matched to an entry point by its port only.
  An instance with several addresses has one entry point per address
  and port, so a listener on 443 is served on every address of the
  instance *(to prove: `ingress-entry`)*.

## 4. Options (sketch)

Inventory settings are JSON: strings, numbers, lists, attribute sets.
No package, no path into the store, no secret.

### 4.1 Role `entry`

The same on every entry machine of an instance, but `addresses`,
which a machine may override.

| Option | Default | Meaning |
| --- | --- | --- |
| `cluster` | `null` | The kube instance this instance reads. `null`: host backends only |
| `scope.kind` | `"namespaces"` | `"namespaces"` or `"cluster"` (§6.2) |
| `scope.namespaces` | `[]` | The namespaces the instance reads. With `"cluster"`: the namespaces whose Secrets it may read |
| `addresses.ipv4` | `[]` | Addresses the instance listens on. Floating or the machine's own: the same shape (§5) |
| `addresses.ipv6` | `[]` | Addresses or one prefix (a routed /64, less Jool's /96) |
| `entryPoints.<name>` | `web` 80, `websecure` 443 with HTTP/3 | `{ port; protocol = "tcp" or "udp"; http3 = false; }`. The declared list of §3: a deploy and a restart to add one |
| `providers.gateway.enable` | `true` | Gateway API: HTTPRoute, GRPCRoute, TLSRoute, TCPRoute |
| `providers.gateway.gatewayClass` | `"ingress-<instance>"` | The GatewayClass the instance serves |
| `providers.ingress.enable` | `false` | Kubernetes Ingress |
| `providers.crd.enable` | `true` | IngressRoute, IngressRouteTCP, IngressRouteUDP, Middleware, TLSOption |
| `providers.docker.enable` | `false` | Containers on this machine only, by label (§7.4) |
| `tags` | `[]` | Names a backend may ask for instead of the instance's name (§7.1) |
| `hostnames` | `[]` | Names of Kubernetes sites, for the DNS export (§5.4). Host backends add their own |
| `sources` | `[]` | CIDRs admitted to the instance's addresses, in nftables. Empty: anyone |
| `trustedProxies` | `[]` | CIDRs whose `X-Forwarded-*` headers Traefik believes. Must lie inside `sources` when that is set |
| `clientAuth.mode` | `"off"` | `"require"`: Traefik requires and verifies a client certificate on every TLS entry point |
| `clientAuth.ca` | `null` | The CA certificates clients are verified against (PEM text: public, no secret) |
| `acme` | `null` | For host backends only: `{ email; dnsProvider; }`, the DNS challenge per machine (§6.4) |
| `crowdsec.enable` | `true` | The machine runs CrowdSec and its bouncer (§9). False on one instance of a machine and true on another is an evaluation error |
| `crowdsec.localApi` | `null` | The machine that runs the shared Local API. `null`: every machine its own, bans are not shared |
| `jool.enable` | `false` | Stateful NAT64 into the pool (§8). Needs `cluster` |
| `jool.prefix6` | `null` | The /96 of `addresses.ipv6` that Jool owns |
| `jool.pool` | `null` | The name of the cluster's pool. Its IPv4 block sets the size of the lock |

### 4.2 Role `backend`

| Option | Default | Meaning |
| --- | --- | --- |
| `endpoints.<name>` | `{}` | The fields of §7.1, for a service on this machine that is no clan service (a declared container, a unit of the machine's own configuration) |
| `open` | `true` | Open each endpoint's port for the entry machines' addresses only, on the link they arrive by (§7.3) |

### 4.3 Evaluation errors

- Two instances on one machine with one address and port in common,
  or one of them listening on every address.
- An instance without addresses that is not the only one on its
  machine.
- `jool.enable` without `cluster`, `prefix6` or `pool`; a `prefix6`
  outside `addresses.ipv6`; two entry machines of one cluster with
  different Jool settings.
- `clientAuth.mode = "require"` without a CA; `trustedProxies` outside
  `sources`.
- A backend that names an instance or a tag nobody has; a backend no
  entry machine can reach by the rule of §7.2; two backends with one
  hostname on one instance; an extra port whose entry point the
  instance does not declare; two backends on one UDP entry point, or
  on one TCP entry point without TLS (§7.1).
- An `ingress_backend` export on a machine without the role `backend`
  (the pattern of `specs/edge-ecmp.md` §9.1).
- An entry machine that is a cluster node, where §11 item 9 says so.
- `scope.kind = "cluster"` with an empty `scope.namespaces` is a
  warning, not an error: the instance then serves no certificate from
  the cluster.

## 5. Addresses

### 5.1 One shape

- An address in `addresses` is an address, whoever makes it arrive
  (D183):

| The address is | Who makes it arrive | `ingress` does |
| --- | --- | --- |
| the machine's own | netif | binds it |
| a floating IPv4 | `floating-ip` moves it; the provider routes it to the holder | binds it on every entry machine, also where it does not arrive yet |
| a routed or floating IPv6 prefix | netif or `floating-ip` | accepts the whole prefix with one `local` route in table `local`, and binds what it needs |

- Field test 2026-12-24: one `local` route accepts the whole routed
  prefix. A socket bound to one address of it needs
  `net.ipv6.ip_nonlocal_bind=1`; a wildcard listener does not.
  `ingress` sets the sysctl and writes the route through IfState
  (`specs/netif.md`: the one static renderer, D61).
- A floating IPv4 is bound the same way on a machine that does not
  hold it: `net.ipv4.ip_nonlocal_bind=1`, no address on a link. So
  Traefik runs on every entry machine all the time and a move needs
  no restart *(to prove: `ingress-two-entries`)*.
- UDP entry points are bound per address, never to the wildcard:
  a wildcard UDP socket answers from the wrong source on a floating
  address (field test 2026-12-24; the same finding as
  `specs/edge-ecmp.md` §9.2, run H1b).

### 5.2 Several instances on one machine

- Each instance binds its own addresses. Two instances never share an
  address and port (an evaluation error).
- Listening on every address (`0.0.0.0`, `[::]`) is for the only
  instance on a machine.
- IPv4 is scarce (§11 item 8): two instances that both need port 443
  on IPv4 need two IPv4 addresses. On IPv6 each instance takes its own
  address of the prefix.

### 5.3 What `floating-ip` must learn

Today `floating-ip` moves the addresses of one `edge` entry, or a
site's gateway routes (`specs/floating-ip.md` §3, §10). For `ingress`
it moves, as one unit between the entry machines (D189):

1. the floating IPv4 addresses of every instance on the machine set;
2. the floating IPv6 prefix;
3. the provider route of the pool (§8.3), while that design stays.

| Change | Where |
| --- | --- |
| A candidate may be an entry machine of `ingress`, not only a border of `edge` | `floating-ip`: the eval assertion of §3 there |
| The unit to move is read from the `ingress` export (addresses, prefix, pool route) | `floating-ip`, the export `ingress` |
| Health of a candidate: its Traefik answers on loopback (`ping`), its bouncer runs, and with Jool its instance is up | a hook like the site's (`specs/floating-ip.md` §10), from `ingress` |
| A candidate that is no cluster node has no kubelet identity for the lock | open (§14 Q9): the lock needs an identity of its own |
| The built-in providers move addresses and no routes | already owed (`specs/site.md` §10 step 7) |

- One holder serves everything at a time. Shards beyond one are warm
  standbys, unless each holds addresses of its own (two floating
  addresses, two DNS records).
- A move drops what is open (§11 item 5).

### 5.4 DNS: the boundary

- Records are cloud objects. The infra clans make them (tofu, from
  the provider's facts). `ingress` writes no record and holds no DNS
  provider token for records.
- What `ingress` exports for them: per instance, `hostnames` (the
  `hostnames` setting and every host backend's) and `addresses` (as
  declared). An infra clan turns that into records.
- A hostname made at run time in the cluster (an HTTPRoute) is not
  known at evaluation. It is covered by a wildcard record, or by
  external-dns on day 2.
- The DNS challenge of cert-manager is a different token, in the
  cluster, day-2 (§6).

## 6. Traefik, certificates and the token

### 6.1 Traefik

One process per instance, a systemd unit, sandboxed like every host
service here (`DynamicUser`, `CAP_NET_BIND_SERVICE` only, credentials
by `LoadCredential`).

| Part | Rule |
| --- | --- |
| Static configuration | Rendered by Nix: entry points, providers, the access log. A change restarts the unit |
| Dynamic configuration | The cluster's objects (run time) and one directory of files (§7), watched |
| Load balancing | Straight to pod addresses (`nativeLBByDefault` false): Traefik balances, no second hop through a Service address |
| TLS termination | Certificates from Secrets (§6.4) or from files |
| TLS passthrough | IngressRouteTCP with `tls.passthrough`, routed by SNI. By a Gateway API TLSRoute *(not verified)* |
| HTTP/3 | Per entry point; it takes the same UDP port. Only routers with TLS |
| Layer 4 | TCP and UDP entry points from the declared list. TCP rules know SNI, the client's address and ALPN, never the destination address; UDP has no rule at all. So one UDP entry point, or one TCP entry point without TLS, leads to one backend |
| The access log | JSON, one file per instance. Traefik does not rotate it: logrotate, then `USR1` |
| Health | The `ping` endpoint on loopback, for `floating-ip` and monitoring |

### 6.2 Scope and RBAC

Kubernetes RBAC binds a role in one namespace or in the whole cluster.
It has no selector by label. So "readable only in namespaces labelled
for the instance" is built from named namespaces:

| `scope.kind` | The identity may read | Bound by |
| --- | --- | --- |
| `namespaces` | In each of `scope.namespaces`: Services, EndpointSlices, Secrets, ConfigMaps, Gateways, routes, Traefik objects. In the cluster: GatewayClasses, IngressClasses and the list of namespaces | One RoleBinding per namespace; one small ClusterRole |
| `cluster` | In the cluster: the same kinds without Secrets. Secrets only in `scope.namespaces` | One ClusterRoleBinding; one RoleBinding per namespace for Secrets |

- The kube services label each named namespace
  `clan.lol/ingress-<instance>=allow`, so the label says what the
  bindings do. The label does not grant anything by itself.
- Open *(to prove: `ingress-entry`)*: Traefik's Kubernetes providers
  take one list of namespaces for every kind they watch. Whether an
  instance can watch routes in the whole cluster and Secrets in some
  namespaces only is not known. If it cannot, a `cluster` instance
  reads every Secret of the cluster or keeps its Gateways and their
  Secrets in named namespaces (§14 Q2).
- The rules Traefik's own manifests ask for are in §13. They include
  `update` on the status of Gateways and routes, and nothing else that
  writes.

### 6.3 The token and the way to the API

- The credential is a bearer token: Traefik's Kubernetes providers
  take an endpoint, a token and a CA file, and no client certificate
  (§13).
- It is one shared clan var per instance, `ingress-<instance>-token`:
  random, made by the generator, deployed to the cluster's servers and
  to the instance's entry machines (D186).
- How the cluster knows it: recommended, the API server's static
  token file (§14 Q1). The kube services render one line per instance,
  user `clan-ingress-<instance>`, group `clan-ingress`. Kubernetes
  reads that file at start only, and a static token never expires
  (§13): a rotation is a new var, then a restart of each API server in
  turn, then of the instance's Traefik.
- Not a service-account token minted offline (`SPEC.md` §5 refuses
  those), and not a token copied out of the cluster by hand.
- On an entry machine the token is a unit credential of its
  instance's Traefik only. Never in the store.
- The way to the API: a loopback HAProxy in front of the cluster's
  servers, as every node has (D76), one per cluster on the machine.
  Traefik's `endpoint` is that front; `certAuthFilePath` is the
  cluster's server CA (a public var) *(to prove: the API certificate
  is valid for the loopback name)*.

### 6.4 Certificates

| Case | Who issues | Where the key lives |
| --- | --- | --- |
| A site in the cluster | cert-manager in the cluster (day-2), by the DNS challenge | A Secret in the Gateway's namespace. Traefik reads it through the API |
| A host backend, public name | The entry machine's own ACME client (`acme`), DNS challenge, one certificate per machine | The machine's state directory |
| A host backend, private CA | A clan var | The entry machines' credentials |

- No ACME store is shared between entry machines (owner, 2026-12-24).
  Every entry machine of an instance orders its own certificate for a
  host backend. Let's Encrypt's limit of duplicate certificates is
  then a bound on the number of shards *(not verified)*.
- The DNS challenge is recommended everywhere: it needs no inbound
  path, so it works behind a CDN, for a wildcard and before the
  address arrives.
- Field test 2026-12-24 (cert-manager 1.22, a private CA issuer): a
  Certificate named by a listener, and one made by the Gateway
  annotation `cert-manager.io/cluster-issuer`, were both served by
  Traefik outside the cluster. A forced reissue was served within
  seconds, with no restart. HTTP/3 worked on it. ACME was not tested.
- Traps:
  - With the annotation on a Gateway, cert-manager manages the
    certificate of every listener of it. A hand-made Certificate for
    the same Secret then conflicts (field test).
  - cert-manager skips a listener without a hostname, with
    `Passthrough`, or whose Secret is in another namespace (§13).
  - An HTTPS listener needs `certificateRefs` (field test).
  - Gateway API support in cert-manager is off until it is turned on
    (`config.gatewayAPI.enabled`, §13).
- Mutual TLS toward a client (the `cloudflare` instance) has two
  homes and needs both closed:
  - host backends and Traefik CRD routes: the `default` TLS options
    of the instance, rendered from `clientAuth`;
  - Gateway listeners: Traefik does not apply the `default` TLS
    options to them (§13). The Gateway itself asks for the client
    certificate (`spec.tls.frontend`, a ConfigMap with `ca.crt`).
    A Gateway that leaves it out is open to anyone who reaches the
    address. `sources` in nftables is therefore the gate that always
    holds for such an instance; the certificate is the second
    *(to prove: `ingress-mtls`)*.

## 7. Backends that are no Kubernetes object

### 7.1 The export

One export interface, `ingress_backend`, schema version 1 (D190). Any
clan service may declare it, per machine, with `mkExports`. `ingress`
reads it with `selectExports` and never knows a backend by name.
Every leaf has a default: the clan CLI deep-evaluates exports.

```nix
# from the headscale service, on its server machine
ingress_backend.endpoints.control = {
  hostnames = ["hs.example.com"];
  port = 8085;
  protocol = "http";            # http, https, h2c, tcp, udp
  tls = "terminate";            # terminate, passthrough
  healthPath = "/health";       # null: no active check
  instance = null;              # an instance's name, or
  tag = "public";               # a tag an instance carries
  extraPorts = [];              # [{ port; protocol; entryPoint; }]
};
```

| Field | Default | Meaning |
| --- | --- | --- |
| `hostnames` | `[]` | The names the instance routes to this backend. Empty with `tcp` or `udp` only |
| `port` | `0` (unset: an evaluation error) | Where the service listens |
| `protocol` | `"http"` | How Traefik speaks to it |
| `tls` | `"terminate"` | `"passthrough"`: the service holds its own certificate; routed by SNI |
| `healthPath` | `null` | An HTTP path Traefik checks; an unhealthy server takes no request |
| `instance`, `tag` | `null` | Which instance fronts it: exactly one of the two |
| `extraPorts` | `[]` | More layer-4 ports, each on a declared entry point of the instance |

From each endpoint `ingress` writes one file of Traefik's file
provider on every entry machine of the instance: a router per
hostname, a service with one server per backend machine, the health
check. The files are in the store and the directory is a link:
a deploy swaps them, Traefik's watch loads them.

### 7.2 The reachability rule

| The backend is | Traefik dials | Who may reach the port |
| --- | --- | --- |
| on the entry machine itself | loopback | loopback only |
| on another machine of the same site | the backend's address on the site's node link | the entry machines of the instance, by address, on that link |
| on another site | the backend's address, through the site `gateway` (`specs/site.md` §5), or its tailnet address | the same, as the gateway or the tailnet lets through |
| not reachable by any of these | an evaluation error | |

- The entry machines' addresses come from the `ingress` export; the
  backend's from its `node_transport` export (a `site` role `host`, or
  a fabric member).
- Between an entry machine and a backend on another machine the hop
  is plain HTTP on the site's private network unless the backend
  serves TLS (`protocol = "https"`). On a cloud site the provider
  checks senders there (`specs/site.md` §6); on a LAN it does not.
  Stated, not solved.

### 7.3 The role `backend`

- It opens each endpoint's port for the entry machines' addresses
  only, on the link they arrive by. An app service writes no firewall
  row for it.
- It tells the app how to trust the forwarded client address: the
  entry machines' addresses, as a list the app service reads from the
  `ingress` export (Headscale's `trusted_proxies`).
- It may declare endpoints itself (`endpoints`) for what is no clan
  service.

### 7.4 Systemd and Docker, same host and another host

| Backend | Same machine as Traefik | Another machine |
| --- | --- | --- |
| A systemd service | The export; loopback | The export; the site's link |
| A container a clan service declares (`oci-containers`) | The export; the published port on loopback | The export; the published port, opened by the role `backend` |
| A container nobody declared | Traefik's Docker provider, off by default, by label, this machine only | Not offered |

- The Docker provider needs the Docker socket. Upstream warns that
  this is access to the host (§13). So it is off by default, and a
  socket proxy that only lists containers is the planned form
  *(to prove: `ingress-backend`)*.
- Docker and the guards on one machine: `specs/host-services.md` §7.2.

### 7.5 Headscale, the day-one example

| Part | Today (`specs/headscale.md`) | Behind `ingress` |
| --- | --- | --- |
| TLS | Headscale itself, or the machine's nginx (D128) | A third mode, `tls.mode = "ingress"`: Headscale on plain HTTP on loopback or the site link, and the export |
| The certificate | Headscale's ACME, or nginx's | The instance's (§6.4), per entry machine |
| The client's address | Seen directly, or from loopback's header | From the entry machines' header only |
| The DERP relay (HTTPS, an upgrade) | Served by Headscale | Through Traefik *(to prove: `ingress-backend`; `headscale-nginx` HN04 proved it through nginx)* |
| STUN (UDP 3478) | Served by Headscale | **Not through a proxy** (below) |
| The per-source limit (D124) | nftables on the Headscale machine | CrowdSec and the instance's own limits on the entry machine; the old table would count the entry machine as one source |

- STUN tells a client the address the server sees it from. Behind a
  UDP proxy, or behind Jool, the server sees the entry machine. The
  answer is then wrong for every client and NAT traversal breaks
  without an error. So the STUN port stays on a public address of the
  Headscale machine itself, or Headscale's own relay is switched off
  and another relay is used (§14 Q7). Only the HTTPS part goes through
  `ingress`. How Headscale's relay map names a separate STUN address
  is *(not verified)*.
- The second example is the metrics stack (`specs/host-services.md`
  §9): Grafana behind a hostname, Prometheus and Alertmanager only if
  the owner asks. The `monitoring` service declares the export.

## 8. Jool: a public IPv6 address for every labelled Service

Opt-in, off by default (D188). One Jool per cluster on an entry
machine, whatever the number of instances.

### 8.1 What it is and is not

- Stateful NAT64, inbound only: an IPv6 client reaches an IPv4
  LoadBalancer address of the pool.
- D149 stands: no machine depends on NAT64 to reach anything, and no
  machine is IPv6-only. The `nat-gateway` service is not coming back.
- The mapping needs no state per Service. A /96 of the entry's IPv6
  prefix is Jool's. The last 32 bits are the IPv4 address:

| | Example |
| --- | --- |
| The entry's prefix | `2001:db8:0:1::/64` |
| Jool's /96 (`jool.prefix6`) | `2001:db8:0:1:64::/96` |
| The pool (`jool.pool`), a private LB-IPAM pool | `198.51.100.0/24` (a documentation range; in real life a private range) |
| What the lock admits | `2001:db8:0:1:64::c633:6400/120` |
| A Service with the pool address `198.51.100.7` | answers at `2001:db8:0:1:64::c633:6407` |

- A Service opts in the way every Service names a pool: the label
  `clan.lol/pool: <pool>` (`specs/kube.md` §5). Nothing changes on
  the entry machine when a Service is made.
- Two Services on the same port get two addresses and two sets of
  pods. Field test 2026-12-24: two Services made at run time on the
  same UDP port each answered on their own address from their own
  pods, over all three nodes (5/5/2 and 4/5/3 of 12).
- Cilium balances, not Jool. Jool only translates.
- The rest of the prefix is Traefik's (an evaluation error where the
  two meet).

### 8.2 The lock

- Jool translates whatever its /96 can name: any IPv4 address at all.
  Without a gate a client could reach a ClusterIP, a pod, a node or
  the private network through it.
- The lock is an nftables rule ahead of Jool: a packet to the /96
  passes only when its destination is inside the pool's slice. Every
  other one is dropped and counted.
- Field test 2026-12-24: a ClusterIP, a pod, node addresses and an
  unused pool address through the /96 all timed out.
- Jool runs in a network namespace of its own. Upstream advises it:
  a translated packet skips the `FORWARD` hook, and a Jool attached to
  Netfilter takes every packet of its namespace (§13). The lock and
  CrowdSec's sets are in the host's namespace, on the way in.
- The lock's table is a guard table of the shared verifier
  (`specs/guards.md` §5): removed or changed in place, the machine
  closes and the table is put back.
- Jool's source addresses (pool4) and port range must not meet the
  ephemeral ports of the namespace (field test, Jool 4.1.15).

### 8.3 The way to the pool, and its single target

| The entry machine is | The pool is reached by | Speed in (field test, 1 and 8 flows) |
| --- | --- | --- |
| a cluster node | a veth from Jool's namespace that Cilium serves | 7.0 and 9.3 Gbit/s to a pod on the same node; 4.8 and 6.6 to a pod on another node |
| no cluster node | one provider route for the pool, to one cluster node; Cilium serves it there on the private card | 2.0 Gbit/s through the 2-vCPU machine |

- The provider's private network is routed through the provider's
  gateway: a machine cannot choose another machine as next hop. So
  ECMP from the entry machine to the nodes needs a tunnel, and a
  tunnel there runs near 1 Gbit/s (field test: 0.82 to 1.13).
  The one route is the price of no tunnel.
- That route is the pool route of D143 and D163: `floating-ip` moves
  it among cluster nodes, with its own lock (§11 item 1).
- A Service of the pool answers on every node. The route's target
  hands a connection to pods on other nodes, so such a Service needs
  `externalTrafficPolicy: Cluster`. Today admission sets `Local` on
  every LoadBalancer (DP-K2, `specs/kube.md` §11.3). The kube
  services must exempt the pools an `ingress` export names (§10.2).
  Nothing is lost by it: the client's address is already gone at
  Jool.
- Cilium's own NAT46x64 gateway is not usable here (field test): it
  needs IPv6 on in Cilium, has the fixed prefix `64:ff9b::/96` and
  selects no Service.
- Jool's session sync between two entry machines exists upstream for
  active and passive pairs (§13). Not planned for the first build:
  a move drops the sessions (§11 item 5).

## 9. CrowdSec

Built in, on by default (D187). One engine and one firewall bouncer
per machine, shared by every instance on it.

| Part | Rule |
| --- | --- |
| Detection | The engine reads every instance's access log. Installed with it: the Traefik collection and the parser `crowdsecurity/syslog-logs` (without it the field test parsed 0 of 21 JSON lines) |
| Start order | The engine starts after the access logs exist (field test: it found no file otherwise) |
| Remediation | The nftables bouncer in set-only mode: it fills two sets, the service owns the table, the chains and the rules |
| Where | Prerouting, ahead of Traefik, of Jool and of every forwarded packet. sshd's ports are exempt: a ban never locks the deploy path |
| Sharing | One Local API for the entry machines of a set (`crowdsec.localApi`); every engine sends its alerts there and every bouncer reads its decisions from there *(to prove: `ingress-crowdsec`)* |

- Field test 2026-12-24 (CrowdSec 1.8.2, bouncer 0.0.38): a manual
  ban of a client's IPv4 and IPv6 address refused HTTP on both
  families, HTTP/3, Jool TCP and UDP and a Traefik UDP entry point.
  Another client was not affected. All answered again after the ban
  was lifted. A scan for sensitive files (14 requests) was banned
  within 30 s.
- A firewall reload empties the bouncer's sets until the bouncer
  starts again (field test). Decided (§11 item 6): the bouncer is
  restarted after every load of the table, and the gap is open, not
  closed.
- Behind a CDN (the `cloudflare` instance) the packet's source is the
  CDN. So:
  - detection uses the client's address from the header, which
    Traefik writes to the log only for `trustedProxies`;
  - a ban in nftables cannot drop that client: it would have to drop
    the CDN. The ban must act in Traefik (a bouncer plugin that reads
    the same Local API) or at the CDN. Open (§14 Q5).
- The Local API is one machine. While it is away every bouncer keeps
  the bans it has and learns no new one *(not verified)*.
- An engine that can reach the Local API can ban any address there
  (upstream's own warning, §13). The Local API listens on the site's
  private link only, and its credentials are clan vars per machine.

## 10. What it reads, exports and asks of others

### 10.1 Exports

| Export | Scope | Fields |
| --- | --- | --- |
| `ingress` (new, version 1) | entry machine in instance | `instance`, `cluster`, `scope`, `tags`, `addresses` (as declared), `private` (the machine's addresses on the site link, for backends' firewalls and trusted proxies), `hostnames`, `gatewayClass`, `ingressClass`, `jool` (`prefix6`, `pool`), `floating` (what moves as one unit, §5.3) |
| `ingress_backend` (new, version 1) | a machine, declared by any service | §7.1 |

`ingress` reads: `kube_cluster` (name, members and which are servers,
`apiPort`, the pools and their blocks: the Jool pool's size),
`node_transport` (its own and the backends' addresses, the site),
`netif` (links and addresses), `ingress_backend`, `floating_ip`.
As `edge` does, by export, never by another service's role names
(D58).

No secret is in an export.

### 10.2 What the kube services add

Read from the `ingress` export of the instances that name the
cluster, as the `floating_ip` export is read today
(`specs/floating-ip.md` §9, "the cluster's side"):

| Addition | Detail |
| --- | --- |
| The identity | One line per instance in the API servers' static token file, from the shared var (§6.3) |
| RBAC | The roles and bindings of §6.2, in the bundle. The named namespaces exist and carry the label |
| CRDs | Gateway API (standard channel) and Traefik's, pinned artifacts of external-systems/pkgs, in the bundle. Off unless an `ingress` instance names the cluster (the rule of D155) |
| The GatewayClass | One per instance, in the bundle. Gateways and routes are never rendered |
| A firewall row | The API port on the servers for the entry machines that are no member, by address (`specs/kube.md` §11.1) |
| The pod gate | A pod admits an instance's entry machines when it, or its namespace, is labelled `clan.lol/ingress-<instance>=allow`. Today a machine that is no node is `world`, and `clan.lol/outside=allow` would open the pod to everyone, on an `hcloud` site to the internet at its public IPv6 address |
| The Jool pool | `externalTrafficPolicy: Cluster` allowed for Services of that pool, and the entry machines in its source ranges (§8.3) |
| Admission | A Gateway or an IngressRoute of an instance's class only in the instance's namespaces *(optional; §14 Q10)* |

This changes `SPEC.md` §3.2 and §5 for a host proxy and its CRDs
(D182). Cilium stays networking only (D1): its Gateway API and
ingress controller stay off.

### 10.3 Other services

| Service | Change |
| --- | --- |
| `floating-ip` | §5.3 |
| `site` | An entry machine that is no node is a `host` of the site (`specs/site.md` §3). The pool route is the site's (D162, D163) |
| `lib/guards` | The entry tables are guard tables: the lock, `sources`, the bouncer's chains. `ingress` forwards nothing but Jool's pair; it sets no forwarding sysctl itself |
| `headscale`, `monitoring` | The export, and a mode without their own TLS (§7.5) |
| `edge` | None. Its §9 (host backends behind an entry) stays as decided; a backend picks one of the two per endpoint |

### 10.4 The bypass path

Supported, outside `ingress` (D191): a floating IPv4 in a public pool
on the pod's own node with `externalTrafficPolicy: Local`, the entry
kind `local` of `edge` (`specs/edge-ecmp.md` §11). Full speed, the
client's address kept, one node serves. For a heavy or
address-sensitive layer-4 Service (a game server, a mail server, a
TURN relay).

### 10.5 Packet paths

HTTP through Traefik:

1. The client's packet arrives on the holder's public link.
2. nftables: `sources` of the instance, then CrowdSec's sets.
3. Traefik terminates TLS (HTTP/3: QUIC on the same UDP port).
4. Traefik picks a pod address from the route's Service and opens its
   own connection from the entry machine's private address.
5. The provider's pod route carries it to the pod's node (no tunnel).
6. The pod sees the entry machine as the sender; the client's address
   is in `X-Forwarded-For`.
7. The answer returns the same way.

TLS passthrough:

1. to 2. as above.
3. Traefik reads the SNI of the ClientHello and does not terminate.
4. It opens a TCP connection to the backend and copies bytes.
5. The backend holds the certificate. It sees the entry machine as
   the sender, unless it takes the PROXY protocol.

Traefik layer 4 (a declared entry point):

1. to 2. as above.
3. Traefik accepts on the entry point: TCP, or UDP bound to that
   address.
4. One backend per UDP entry point; TCP may split by SNI.
5. The backend sees the entry machine as the sender.

Jool:

1. An IPv6 client's packet arrives for an address of the /96.
2. nftables: CrowdSec's sets, then the lock.
3. Jool, in its namespace, writes an IPv4 packet: the source is its
   own pool4 address and port, the destination the pool address.
4. The packet goes to the pool: over the veth on a node, or by the
   provider's route to one node.
5. Cilium on that node balances to a pod of the Service, on any node.
6. The pod sees a private address. The answer returns to Jool, which
   translates it back.

## 11. Security model and the known holes

What an entry machine is: the one machine of a site that the internet
talks to on purpose. It holds one read token per instance, the
private keys of host backends' certificates, and CrowdSec's
credentials. It holds no kubeconfig that writes, no CA key, no
provider token unless it is a `floating-ip` candidate.

| # | Hole | Closed, or left |
| --- | --- | --- |
| 1 | The pool route: one provider route to one cluster node. That node dead, every Jool Service is dark until the route moves | Left, bounded: `floating-ip` moves the route among nodes (D143: about 8 s plus the provider). Removed where the entry machine is a cluster node, or if the entry machine can balance the pool itself (§14 Q8). *(to prove: `ingress-jool`; the time: a field check)* |
| 2 | All ingress and its replies pass one machine's network limit | Left, stated: Traefik layer 4 ran at 2.4 to 2.5 Gbit/s and Jool at 2.0 through the 2-vCPU machine, 35 % CPU; the server type's network was the limit (field test). Ways out: a larger entry machine, an entry machine that is a node, the bypass path (§10.4) |
| 3 | The token on an internet-facing machine | Narrowed: one token per instance, read-only but status; Secrets in named namespaces only; rotation by a var (§6.3). A thief of a `namespaces` token reads those namespaces' Secrets, Services and routes. A thief of a `cluster` token reads every Service, EndpointSlice, ConfigMap and route of the cluster, and Secrets where §6.2's open point lands. He reaches every pod the entry machine reaches, with or without the token. An IngressRoute may name a Service in another namespace only when `allowCrossNamespace` is on: it stays off |
| 4 | No detection for layer 4 behind Jool: the app logs a private address | Left, narrowed: bans made elsewhere still act there (the sets are ahead of Jool). Planned: per-source rate limits in nftables on the /96, as `headscale` has (D124), and CrowdSec reading the firewall's log of them *(not verified)*. An app that needs the client's address uses the bypass path |
| 5 | Jool sessions and Traefik connections drop when the addresses move | Left, stated. HTTP clients retry; long-lived TCP and UDP sessions break once per move. Planned moves are drained first (`floating-ip`, R15d). Jool's session sync is not planned (§8.3) |
| 6 | The bouncer's sets are empty after a firewall reload | Decided: the bouncer restarts after every load of its table and fetches every decision again; the gap fails **open** for bans only (seconds, measured in `ingress-crowdsec`). Failing closed would drop every site at every deploy. The lock, `sources` and the guards never fail open: they are static rules under the verifier |
| 7 | Traefik is on the path of everything of its instance: one bad dynamic object or file can break all its sites | Narrowed by instances: a tenant's instance breaks the tenant only. Files are checked at build time. Traefik keeps its last valid configuration when a provider hands it a bad one *(not verified)*. A cluster-scoped instance stays one blast radius: who may write a Gateway of its class is RBAC's (§14 Q10) |
| 8 | IPv4 scarcity: two instances cannot share a port on one IPv4 address | Left, stated: an IPv4 address per instance that needs 443 on IPv4, or the instance is IPv6-only (behind a CDN that speaks IPv4 to clients), or the sites share one instance |
| 9 | An entry machine that is also a cluster node: its public link is a Cilium device there (the entry kind `local`), and Cilium answers LoadBalancer addresses and NodePorts ahead of any socket and of nftables | Narrowed by a rule: an address of an instance is in no LB-IPAM pool of the cluster (an evaluation error), and NodePort Services and pod host ports are refused already (`specs/kube.md` §11.3). With the entry kind `ecmp` the uplink is steered into the edge VRF: `ingress` and `edge` on one uplink is an evaluation error until a suite shows it. *(to prove: `ingress-entry-node`)* |
| 10 | STUN and every protocol that reports the client's address break behind a proxy or NAT64 (§7.5) | Closed by a rule: such a port is not fronted; it stays on the backend's own address or takes the bypass path |
| 11 | A banned client behind a CDN cannot be dropped in nftables (§9) | Open (§14 Q5) |
| 12 | Mutual TLS of a Gateway is the Gateway author's to ask for (§6.4) | Narrowed: `sources` in nftables always holds. Admission that requires it: open (§14 Q10) |

Also true, and not a hole of this design: the hop from Traefik to a
pod is plain HTTP on the provider's private network unless the pod
serves TLS.

## 12. Comparison and evidence

### 12.1 The ways in (field test 2026-12-24, one cloud site)

| Way | Who serves | The client's address | Protocols | Speed in | When a node dies |
| --- | --- | --- | --- | --- | --- |
| `ingress`, Traefik | every node's pods, by pod address | a header (HTTP); lost on layer 4 | HTTP 1.1, 2, 3, gRPC, TLS, declared TCP and UDP ports | 2.4 to 2.5 Gbit/s through the 2-vCPU machine | not measured (with all nodes up: 15 of 15, spread 5/5/5) |
| `ingress`, Jool | every node's pods, through Cilium | lost | TCP, UDP, ICMP, IPv6 clients only | 2.0 Gbit/s through that machine | the pool route's node: hole 1 |
| `edge`, kind `ecmp` | every node with a ready pod | kept | any | about 1 Gbit/s to other nodes (the tunnel) | 0 of 270 failed on a pod's loss |
| `edge`, kind `local` (the bypass path) | the holder's own pods | kept | any | 6.9 and 9.8 Gbit/s | the address moves (`floating-ip`) |
| A floating IPv4 in a Cilium pool, `Cluster` | all nodes | lost on other nodes | any | not measured | not measured |
| Cilium DSR | | | | | other nodes never answered |
| The provider's load balancer | all nodes | lost without the PROXY protocol | TCP only, IPv4 and IPv6 | not measured | the provider's health check |

Inside the cluster, for scale: pod to pod TCP 5.9 to 6.5 Gbit/s with
one flow and 9.2 to 10.6 with 16; UDP at 100 Mbit/s without loss.

### 12.2 `ingress` and `edge`

| | `ingress` | `edge` (`ecmp`) |
| --- | --- | --- |
| Layer | 7, and 4 through a proxy or NAT64 | 3 |
| Needs between entry and backends | a routed network | a tunnel per border and backend, BGP, BFD |
| FRR | none | on borders and backends |
| The client's address | a header | the packet's own |
| A new HTTP site | an object in the cluster, no deploy | a Service; the proxy is day-2 |
| A new layer-4 port | Jool: none. Traefik: a deploy | none |
| State on the entry machine | connections, Jool sessions | none (`notrack`) |
| A filter by behaviour | CrowdSec | none |
| The best home | a cloud site with one routed floating address | bare metal, on-prem, a provider with BGP |

Does Jool balance to several pods? No. Jool maps one IPv6 address to
one IPv4 address. Cilium balances that address over the Service's
pods. Does `ingress` use FRR or ECMP? No. On this provider a machine
cannot pick a next hop on the private network, so ECMP to backends
needs a tunnel (§8.3).

### 12.3 Evidence

| Claim | Field (2026-12-24, by hand) | VM suite | Not proven |
| --- | --- | --- | --- |
| Traefik 3.8.0 outside the cluster reads Gateway API 1.7.0 objects and balances to pod addresses | 15 of 15 each for HTTP/1.1, 2 and 3; spread 5/5/5 | none | |
| On a floating IPv4, a fixed IPv6 address and a random address of the routed /64 | yes | none | |
| The client's address as a header, both families | yes | none | |
| cert-manager's Secrets served, a reissue within seconds, no restart | yes, private CA | none | ACME; the DNS challenge |
| Jool: an own IPv6 address per labelled Service, the same port twice, nothing changed on the entry machine | yes | none | |
| The lock | four kinds of address timed out | none | under attack, with a control |
| CrowdSec: a ban refuses HTTP, HTTP/3, Jool and layer 4; detection after the two fixes | yes | none | sharing bans; the reload gap's length |
| Memory of one instance | 519 MB of 3.8 GB used on the machine | none | several instances |
| Two entry machines and a move of the addresses | | none | all of it |
| Several instances reading one cluster | | none | all of it |
| The token, its RBAC, what a thief reads | | none | all of it |
| Mutual TLS with a CDN | | none | all of it |
| The Ingress provider; TLS passthrough | | none | all of it |
| A real backend export; Headscale behind Traefik | | none | all of it |
| Jool's session sync | | none | not planned |
| The entry machine balancing the pool itself | | none | all of it (§14 Q8) |

## 13. Upstream facts this design leans on

Read on 2026-12-24. They move to
`documentation/docs/reference/upstream-facts.md`, with their pinned
versions, when the first code lands.

| Fact | Source |
| --- | --- |
| Traefik's Gateway provider supports Gateway API 1.7.0: HTTPRoute, GRPCRoute, TCPRoute, TLSRoute, ListenerSet, BackendTLSPolicy "from the Standard channel". No UDPRoute is listed | doc.traefik.io/traefik/reference/install-configuration/providers/kubernetes/kubernetes-gateway/ |
| Its options: `endpoint`, `token` (a value or a file), `certAuthFilePath`, `namespaces`, `gatewayClass` ("bind a Traefik instance to a dedicated GatewayClass"; empty: every GatewayClass), `gateways`, `nativeLBByDefault` (default false), `experimentalChannel`. No client certificate option. Outside a cluster `endpoint` is required | the same page |
| The controller name is `traefik.io/gateway-controller`. A listener's port must match an entry point's port. `spec.tls.frontend` (a client certificate, CA from one ConfigMap with `ca.crt`) is supported. The `default` TLS options are not applied to a Gateway listener. A Traefik Middleware attaches by `ExtensionRef` when the CRD provider is on. With ListenerSets every certificate is in one store: "treat `allowedListeners` as a trust boundary" | doc.traefik.io/traefik/reference/routing-configuration/kubernetes/gateway-api/ |
| The CRD provider: `ingressClass`, `labelSelector` (Traefik's own objects only, not Secrets or Services), `namespaces`, `allowCrossNamespace` (default false) | doc.traefik.io/traefik/reference/install-configuration/providers/kubernetes/kubernetes-crd/ |
| The Ingress provider: `ingressClass`, `labelSelector`, `namespaces`, `disableClusterScopeResources` | doc.traefik.io/traefik/reference/install-configuration/providers/kubernetes/kubernetes-ingress/ |
| The RBAC Traefik asks for. Gateway: list and watch on namespaces, Services, Secrets, ConfigMaps, EndpointSlices, ClusterTrustBundles and the Gateway API kinds; `update` on their status. CRD and Ingress: get, list, watch on Services, Secrets, Nodes, ConfigMaps, EndpointSlices, Ingresses, IngressClasses and Traefik's kinds; `update` on Ingress status | github.com/traefik/traefik, tag v3.8, `docs/content/reference/dynamic-configuration/kubernetes-gateway-rbac.yml` and `kubernetes-crd-rbac.yml` |
| An entry point's address is `[host]:port[/tcp|/udp]`. HTTP/3 needs a TCP entry point and takes the same UDP port; only routers with TLS use it. `forwardedHeaders.trustedIPs` and `proxyProtocol.trustedIPs` per entry point | doc.traefik.io/traefik/reference/install-configuration/entrypoints/ |
| TCP rules: `HostSNI`, `HostSNIRegexp`, `ClientIP`, `ALPN`. None on the destination address. A TCP router without TLS uses ``HostSNI(`*`)`` | doc.traefik.io/traefik/reference/routing-configuration/tcp/routing/rules-and-priority/ |
| IngressRouteTCP `tls.passthrough`: "delegates the TLS termination to the backend" | doc.traefik.io/traefik/reference/routing-configuration/kubernetes/crd/tcp/ingressroutetcp/ |
| Client certificates: `clientAuth` with `RequireAndVerifyClientCert`; the `default` options apply where a router names none; two routers of one host with different options fall back to `default` | doc.traefik.io/traefik/reference/routing-configuration/http/tls/tls-options/ |
| The file provider watches a file or a directory (`directory` recommended) by file system notifications | doc.traefik.io/traefik/reference/install-configuration/providers/others/file/ |
| The Docker provider: "Accessing the Docker API without any restriction is a security concern"; `exposedByDefault` is true by default | doc.traefik.io/traefik/reference/install-configuration/providers/docker/ |
| The access log: `ClientHost` is the `X-Forwarded-For` value when present; "Traefik does not rotate the access log file"; `USR1` reopens it | doc.traefik.io/traefik/reference/install-configuration/observability/logs-and-accesslogs/ |
| Plugins are declared in the static configuration by module name and version; local plugins load from a directory | doc.traefik.io/traefik/reference/install-configuration/experimental/plugins/ |
| CrowdSec's firewall bouncer, mode `nftables` with `set-only`: "the component only manages the contents of the sets"; the user creates chains and sets. It "will fetch new and old decisions" from the Local API | docs.crowdsec.net/u/bouncers/firewall/ |
| Several machines, one Local API: engines register with it and send alerts, bouncers read decisions from it; since 1.6.4 bouncers on different machines may share one key; an engine "can push arbitrary alerts to LAPI (and hence can easily lock you out)"; engines share nothing with each other | docs.crowdsec.net/u/user_guides/multiserver_setup/ |
| The collection `crowdsecurity/traefik` holds the parser `traefik-logs` (CLF and JSON) and the base HTTP scenarios. It does not list `syslog-logs`: the field test's finding that it is needed stands on the test alone | app.crowdsec.net/hub/author/crowdsecurity/collections/traefik |
| A Traefik plugin bouncer reads the same Local API and takes the client's address from a header of trusted proxies | plugins.traefik.io/plugins/6335346ca4caa9ddeffda116/crowdsec-bouncer-traefik-plugin |
| cert-manager: Gateway API support is enabled by `config.gatewayAPI.enabled`; the annotations `cert-manager.io/issuer` and `cluster-issuer` on a Gateway make a Certificate per Secret name; a listener needs a hostname, `Terminate` and a Secret in the Gateway's namespace, or it is skipped ("`Passthrough` is not supported"); "the Gateway shim overwrites manual edits to the Certificate it manages" | cert-manager.io/docs/usage/gateway/ |
| cert-manager's DNS challenge has a Cloudflare solver in tree, and `cnameStrategy: Follow` for a delegated zone | cert-manager.io/docs/configuration/acme/dns01/ |
| Jool attached to Netfilter takes every packet of its namespace at `PREROUTING`; a translated packet skips `FORWARD`; "you should probably enclose Jool in a network namespace". 4.1.15 lists kernels up to 6.18 | nicmx.github.io/Jool/en/intro-jool.html |
| Jool's pool4 is the set of IPv4 addresses and ports it sends from | nicmx.github.io/Jool/en/pool4.html |
| Jool's session sync: a daemon per machine, "Only Active/Passive set-ups are supported", every instance must have the same configuration; without it "users need to re-establish all their lasting connections during a failure" | nicmx.github.io/Jool/en/session-synchronization.html |
| Authenticated origin pulls: the CDN presents a client certificate; the shared one "only guarantees that a request is coming from the Cloudflare network", a zone's or a hostname's own certificate tells the account apart; "Enabling AOP in Cloudflare alone does not enforce certificate validation at your origin" | developers.cloudflare.com/ssl/origin-configuration/authenticated-origin-pull/ |
| "A connection from a Cloudflare IP address does not prove that a request passed through your zone"; `CF-Connecting-IP` holds one address | developers.cloudflare.com/fundamentals/reference/http-headers/ |
| "HTTP/3 connection to the origin is not yet supported" | developers.cloudflare.com/speed/optimization/protocol/http3/ |
| Kubernetes' static token file: `--token-auth-file`; "tokens last indefinitely, and the token list cannot be changed without restarting the API server". Client certificates cannot be revoked | kubernetes.io/docs/reference/access-authn-authz/authentication/ |
| A RoleBinding grants in one namespace, a ClusterRoleBinding in the cluster | kubernetes.io/docs/reference/access-authn-authz/rbac/ |

Not found in the pages read, so *(not verified)*: a TLSRoute in
`Passthrough` mode through Traefik's Gateway provider; whether one
bad file or object leaves the last valid configuration in place;
that the bouncer loads every active decision at its start; that Jool
documents the ephemeral port clash (the field test found it);
Let's Encrypt's limits; how Headscale's relay map names a STUN
address.

## 14. Open questions for the owner

Each is worded so that "yes" accepts the recommendation.

1. The token is a static token of the API server, a shared clan var,
   one user per instance; a rotation restarts the API servers one by
   one. (The other way: a service-account token the cluster mints,
   copied to the entry machines by a unit. Then it is no clan var.)
2. A `cluster` instance reads Secrets only in named namespaces, and
   if Traefik cannot watch that way, its Gateways and certificates
   live in those named namespaces and routes attach from other
   namespaces. It never reads every Secret of the cluster.
3. Namespaces are named in the inventory, and the label
   `clan.lol/ingress-<instance>=allow` is set by the kube services. A
   namespace someone labels by hand gets nothing.
4. Pods are opened to an instance by the same label on the pod or its
   namespace, never by `clan.lol/outside=allow`.
5. For an instance behind a CDN, bans act in Traefik through a
   bouncer plugin built from a pinned source in external-systems/pkgs
   (no download at start). Not at the CDN.
6. One machine of the entry set runs the shared CrowdSec Local API.
   While it is away, bans are kept and no new one is shared. No
   second Local API.
7. Headscale's STUN port is not fronted: it stays on a public address
   of the Headscale machine. Only its HTTPS goes through `ingress`.
8. A probe decides whether an entry machine that is no node can
   balance the pool itself (Cilium's or the kernel's load balancer
   fed from the EndpointSlices the token already reads). If it can,
   the pool route goes. Until then the route is moved by `floating-ip`.
9. An entry machine that is no node gets a lock identity of its own
   for `floating-ip`: a static token as in Q1, allowed that one
   object. The lock stays in the cluster.
10. Who may write a Gateway or an IngressRoute of an instance's class
    is enforced by an admission policy of the kube services (by
    namespace), and a Gateway of an instance with
    `clientAuth.mode = "require"` is refused without
    `spec.tls.frontend`.
11. The first build is k3s, a site of kind `hcloud`, an entry machine
    that is no node. An entry machine that is a node, the kind `lan`
    and rke2 follow.
12. CRDs for Gateway API and Traefik are in the bundle only when an
    `ingress` instance names the cluster. A cluster without one stays
    as it is.
13. Each entry machine orders its own certificate for a host backend
    (no shared ACME store), and more than five shards is refused
    until Let's Encrypt's limit is checked.
14. The Docker provider reads the socket through a proxy that only
    lists containers, never the socket itself.

## 15. Build plan

Each step is one PR: the spec's lines first, then the code, then the
suite. A suite's marker is its name in upper case with `_OK`
(`INGRESS_ENTRY_OK`). The provider in a suite is the stand-in of
`k3s-native-hcloud`.

| # | Step | Suite | Only a real provider proves |
| --- | --- | --- | --- |
| 1 | external-systems/pkgs: Traefik, CrowdSec, the bouncer and Jool pinned; the Gateway API and Traefik CRDs as artifacts; airgap images none (host packages) | none (pkgs checks) | |
| 2 | The export interfaces `ingress` and `ingress_backend`; the evaluation errors of §4.3 | nix-unit `ingress` | |
| 3 | Role `entry`, one instance, an entry machine that is no node: the token, the RBAC, the loopback API front, Gateway API over HTTP/1.1, 2 and 3, pod addresses, the pod gate; a thief's reach measured with the token | `ingress-entry` | HTTP/3 through the provider's network; the provider's pod routes to a machine that is no node |
| 4 | Certificates: cert-manager's Secrets, a reissue, the annotation trap, a Secret outside the scope refused | `ingress-certs` (a private CA; an ACME test server for the DNS challenge) | A public ACME issuer |
| 5 | Several instances on one machine and in one cluster: classes, scopes, addresses, one instance's bad object leaves the other alone | `ingress-instances` | |
| 6 | The export `ingress_backend`, the role `backend`: a systemd service and a declared container, on the entry machine and on another machine of the site; Headscale behind Traefik with its relay; the firewall rows | `ingress-backend` | NAT traversal with the STUN port left on the backend |
| 7 | CrowdSec: detection from two instances' logs, a ban on every path, the shared Local API over two machines, the reload gap measured, sshd exempt | `ingress-crowdsec` | |
| 8 | Mutual TLS and `sources`: a client without the certificate, one from outside `sources`, a forged header from outside `trustedProxies` | `ingress-mtls` | The CDN's real certificate and ranges |
| 9 | Jool: the mapping, the lock under attack with controls, two Services on one port, the pool route and its move, the exempted traffic policy | `ingress-jool` | The provider's route to one node and how long a move takes; speed |
| 10 | Layer 4 and passthrough: IngressRouteTCP, IngressRouteUDP per address, TLS passthrough, the Ingress provider | `ingress-l4` | |
| 11 | Two entry machines: `floating-ip` moves the IPv4 addresses, the prefix and the pool route as one unit; loss measured; a drain | `ingress-two-entries` | The real move times; that the provider takes the addresses from the new holder at once |
| 12 | An entry machine that is a cluster node (hole 9) | `ingress-entry-node` | |
| 13 | The hostile suite: scans of an entry machine's public addresses, the token stolen, a hostile tenant in a scoped instance, a forged sender on the private link | `ingress-hostile` | Whether the provider drops a forged sender on its public network |
| 14 | rke2 twins; the kind `lan` | `rke2-ingress-entry` and on | |

Field checks stay by hand until D120's scripts exist: throughput, the
move, ACME, the CDN.
