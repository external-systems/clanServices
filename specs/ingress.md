# ingress: the public front door on entry machines

The design of the `ingress` clan service (D182 to D206).

- Status: `planned`. No code, no suite. Parts were tried by hand on a
  real provider (the field test, two rounds); §12 says which.
- Decisions (`specs/decisions.md`): D182 to D191 are what the owner
  settled on 2026-12-24. D192 to D204 are the owner's answers of
  2026-12-25 to the fourteen questions this spec asked (Q1 to Q14;
  §14 keeps their words) and to seven more points.
- A line marked *(to prove)* names the suite or field check it waits
  for. A line marked *(not verified)* is a claim nobody checked against
  upstream documentation or a machine.
- Nothing here is fixed (owner, 2026-12-23): a rule that a probe or a
  suite disproves is replaced, in a new decision row that names the
  evidence.
- "Field test" is two rounds by hand on a Hetzner Cloud project. Its
  record lives in the owner's private infra clan, not here.
  - Round 1 (2026-12-24 and 25): three 16-vCPU cluster nodes and one
    2-vCPU entry machine. "Field test 2026-12-24", or "field test"
    with no round, means this round.
  - Round 2 (2026-12-25): two 2-vCPU entry machines that are no
    cluster nodes (A and B) and a three-node IPv4-only k3s cluster
    (§12.4).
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
| Bad clients are dropped before any service sees them | CrowdSec: a bouncer on every entry machine, one shared Local API (§9) |
| Certificates need no state on an entry machine | cert-manager in the cluster issues, Traefik reads (§6) |
| A site behind a CDN admits the CDN only | Two locks: the CDN's ranges in the firewall and the CDN's client certificate (§3.1) |
| DNS follows the infrastructure | An export that an infra clan turns into records (§5.4) |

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
- No DNS records. They are the infra clans' and, for names made at
  run time, external-dns's on day 2 (§5.4).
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
| Shard | One of the 1 to n entry machines of an instance. Every shard is active (§3) |
| `node` | In `addresses`: the own address of whichever entry machine runs the instance (§5.1) |
| CDN instance | An instance that only a CDN's proxy may reach (§3.1) |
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
- An instance has 1 to n entry machines and is ACTIVE on every one
  (D202): the same configuration, all serving. Who gets a connection
  is decided by where its address arrives (§5), not by `ingress`:

| The instance listens on | DNS holds | A machine dies |
| --- | --- | --- |
| each machine's own addresses (`node`) | one A and one AAAA per machine: n of each | Its records still point at it until they are removed. Clients retry another record; a CDN's proxy does that itself |
| floating addresses | one A and one AAAA | `floating-ip` moves them to another machine (§5.3) |
| both | both sets | each by its own rule |

- Several instances share one machine when their addresses differ
  (§5.2). Each has port numbers of its own; nftables maps the public
  ports to them. Everything global is named by the instance: the unit
  `ingress-<instance>`, its user, its state directory, its log, its
  vars, its nftables sets.
- What is per machine, not per instance (one of each, whatever the
  number of instances): the CrowdSec engine and its firewall bouncer
  (§9), Jool per cluster (§8), the loopback front of a cluster's API
  (§6.3).
- What every instance has of its own (D203): Prometheus metrics, rate
  limits and timeouts, a health endpoint (§6.1).

### 3.1 The worked example: two instances on the same entry machines

The owner's two instances (D194, D202), with placeholder zones. Both
run on the same two entry machines.

| | `cdn` | `direct` |
| --- | --- | --- |
| Zone | `example.com`, behind a CDN's proxy | `example.org`, DNS only |
| Scope | the whole cluster | one namespace |
| Addresses | `node`, IPv6 only: no IPv4 at the origin | one floating IPv4 and one floating IPv6 address |
| DNS (§5.4) | `*.example.com` and the apex, proxied: one AAAA per entry machine | `*.example.org` and the apex, not proxied: one A and one AAAA |
| Who connects | the CDN's proxy only | anyone |
| Lock 1 | `sources`: the CDN's ranges, in nftables | none |
| Lock 2 | mutual TLS: the CDN's client certificate (authenticated origin pulls) | none |
| The server certificate | the CDN's origin certificate: only the CDN trusts it (§6.4) | a public certificate from cert-manager, the DNS challenge, wildcard |
| The client's address | from the CDN's header, believed only from the CDN's ranges (`trustedProxies`) | the packet's source |
| Bans (§9) | in Traefik, by the pinned bouncer plugin | in nftables |
| HTTP/3 | off at the origin: the CDN does not speak it to an origin (§13). Clients still get it from the CDN. Round 2: HTTP/3 to the mutual-TLS instance timed out (it was not prepared there) | on |
| A machine dies | the CDN stops using that record's address *(not verified: how fast)* | `floating-ip` moves both addresses |

```nix
# inventory, both instances on the entry machines e1 and e2
ingress-cdn.roles.entry = {
  machines = { e1 = {}; e2 = {}; };
  settings = {
    cluster = "prod";
    scope.kind = "cluster";
    scope.namespaces = ["gateways"];          # where its Secrets are read
    addresses.ipv6 = ["node"];
    sources = ["set:cloudflare"];              # lock 1
    trustedProxies = ["set:cloudflare"];
    clientAuth = { mode = "require"; ca = "<the CDN's origin-pull CA, PEM>"; };
    entryPoints.websecure.http3 = false;
    crowdsec.remediation = "plugin";
    dns.zones."example.com" = { names = ["*" "@"]; proxied = true; };
  };
};
ingress-direct.roles.entry = {
  machines = { e1 = {}; e2 = {}; };
  settings = {
    cluster = "prod";
    scope.kind = "namespaces";
    scope.namespaces = ["shop"];
    addresses.ipv4 = ["floating:web"];
    addresses.ipv6 = ["floating:web"];
    dns.zones."example.org" = { names = ["*" "@"]; proxied = false; };
  };
};
```

- The two never meet: `cdn` binds each machine's own IPv6 address,
  `direct` binds the floating addresses. No address and port is in
  common (§5.2).
- Lock 1 alone is not enough: "A connection from a Cloudflare IP
  address does not prove that a request passed through your zone"
  (§13). Lock 2 with the CDN's shared certificate proves only "from
  the CDN's network" too. A certificate of the zone's own tells the
  account apart: that one is used (D205).
- The CDN's ranges are a pinned list in external-systems/pkgs, named
  as a set (`set:cloudflare`). A new range arrives by a bump of the
  pin and a deploy. Nothing is fetched at run time (D194). The CDN
  says its ranges "do not change frequently" and are listed before
  they are used (§13).
- Round 2 (§12.3): both instances ran on both entry machines, each
  with its own Traefik process, GatewayClass, ports and log, and
  mutual TLS on the Gateway of `cdn`. No real CDN was in the test.

### 3.2 Several instances reading one cluster

How an instance finds its own objects in a cluster that several
instances read (§13, Traefik 3.8):

| Provider | The selector | Default here |
| --- | --- | --- |
| Gateway API | `gatewayClass` (one GatewayClass name), `gateways` (named Gateways), `namespaces` | GatewayClass `ingress-<instance>` |
| Kubernetes Ingress | `ingressClass`, `namespaces`, `labelSelector` | off; IngressClass `ingress-<instance>` when on |
| Traefik CRD | `ingressClass` (the value of `spec.ingressClassName` or the old annotation), `labelSelector` (every Traefik object must match), `namespaces` | class `ingress-<instance>` |

- Every Traefik instance has the same Gateway controller name
  (`traefik.io/gateway-controller`); the GatewayClass name is what
  tells two instances apart. Round 2: two instances, each with its
  own GatewayClass, on both machines; both Gateways `Programmed`,
  the routes `Accepted` *(to prove in a suite: `ingress-instances`)*.
- A Gateway listener binds to ONE entry point, chosen by its port
  alone (Traefik's source; round 2). This replaces "one entry point
  per address and port". So:
  - an instance has port numbers that no other instance of the
    machine uses;
  - nftables redirects the public ports (80, 443) of the instance's
    addresses to them (§5.2);
  - a Gateway's listener then names the instance's port, not the
    public one. This follows from the rule; it is not a recorded
    result *(to prove: `ingress-entry`)*.
- A scoped instance's Ingress provider needs the class annotation on
  the Ingress (round 2: such an Ingress was served).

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
| `scope.namespaces` | `[]` | The namespaces the instance reads. With `"cluster"`: the namespaces whose Secrets it may read, and where its Gateways live (§6.2) |
| `addresses.ipv4` | `[]` | A list of entries (§5.1): `"node"`, `"floating:<name>"`, or an address |
| `addresses.ipv6` | `[]` | The same, or one prefix (a routed /64, less Jool's /96) |
| `entryPoints.<name>` | `web` 80, `websecure` 443 with HTTP/3 | `{ port; protocol = "tcp" or "udp"; http3 = false; }`. The declared list of §3: a deploy and a restart to add one. `port` is the public port; Traefik listens on a port of the instance's own (§5.2) |
| `providers.gateway.enable` | `true` | Gateway API: HTTPRoute, GRPCRoute, TLSRoute, TCPRoute |
| `providers.gateway.gatewayClass` | `"ingress-<instance>"` | The GatewayClass the instance serves |
| `providers.ingress.enable` | `false` | Kubernetes Ingress |
| `providers.crd.enable` | `true` | IngressRoute, IngressRouteTCP, IngressRouteUDP, Middleware, TLSOption |
| `providers.docker.enable` | `false` | Containers on this machine only, by label (§7.4) |
| `tags` | `[]` | Names a backend may ask for instead of the instance's name (§7.1) |
| `hostnames` | `[]` | Names of Kubernetes sites that no wildcard covers, for the DNS export (§5.4). Host backends add their own |
| `dns.zones.<zone>` | `{}` | `{ names = ["*" "@"]; proxied = false; }`: the records of the instance's addresses in that zone (§5.4). `ingress` only exports this |
| `gateway.statusAddress` | `null` | A hostname Traefik writes into every Gateway's status, for external-dns (§5.4) |
| `sources` | `[]` | CIDRs, or `"set:<name>"` for a range set pinned in external-systems/pkgs, admitted to the instance's addresses, in nftables. Empty: anyone |
| `trustedProxies` | `[]` | CIDRs or a set, whose `X-Forwarded-*` headers Traefik believes. Empty: nobody's. Must lie inside `sources` when that is set |
| `clientAuth.mode` | `"off"` | `"require"`: Traefik requires and verifies a client certificate on every TLS entry point |
| `clientAuth.ca` | `null` | The CA certificates clients are verified against (PEM text: public, no secret) |
| `acme` | `null` | For host backends only: `{ email; dnsProvider; }`, the DNS challenge per machine (§6.4). With more than five entry machines: an evaluation error |
| `crowdsec.enable` | `true` | The machine runs CrowdSec and its bouncer (§9). False on one instance of a machine and true on another is an evaluation error |
| `crowdsec.localApi` | `null` | The machine that runs the shared Local API (D195). `null`: every machine its own, bans are not shared |
| `crowdsec.remediation` | `"firewall"` | `"plugin"` for a CDN instance: bans act in Traefik (§9). An instance with `trustedProxies` and `"firewall"` is an evaluation error |
| `limits.rate` | `null` | `{ average; period; burst; }` per client address, on every HTTP router of the instance. `null`: none |
| `limits.timeouts` | Traefik's | `{ read; write; idle; }` of the instance's entry points |
| `metrics.enable` | `true` | Prometheus metrics of this instance, on its internal entry point (§6.1) |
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
  `sources`; `trustedProxies` set with `crowdsec.remediation =
  "firewall"`; a range set that the pin does not hold.
- `"node"` in a family the machine has no own public address in;
  `"floating:<name>"` that no `floating-ip` instance names.
- `acme` on an instance with more than five entry machines (§6.4).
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

An entry of `addresses.ipv4` or `addresses.ipv6` is one string
(D202):

| Entry | Means | Resolved from |
| --- | --- | --- |
| `"node"` | the own public address, in that family, of whichever entry machine runs the instance. No address is written | the machine's netif settings, at evaluation, per machine |
| `"floating:<name>"` | the floating address or prefix that `floating-ip` names `<name>` | the `floating_ip` export |
| an address or a prefix | exactly that | nothing |

- The three mix in one list. One instance on two machines with
  `["node"]` listens on two different addresses, one per machine.
- An address is an address, whoever makes it arrive (D183):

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
  no restart. Round 2: both floating addresses moved from A to B and
  nothing was done on B; its rules were there since boot (§12.3)
  *(to prove in a suite: `ingress-two-entries`)*.
- UDP entry points are bound per address, never to the wildcard:
  a wildcard UDP socket answers from the wrong source on a floating
  address (field test 2026-12-24; the same finding as
  `specs/edge-ecmp.md` §9.2, run H1b).

### 5.2 Several instances on one machine

- Each instance has its own public addresses. Two instances never
  share a public address and port (an evaluation error).
- Each instance's Traefik listens on port numbers of its own: a
  Gateway listener finds its entry point by port alone (§3.2).
  nftables redirects ports 80 and 443 of the instance's addresses to
  them.
- Round 2, the instance on floating addresses, through the redirect:
  HTTP/1.1, HTTP/2 and HTTP/3 answered 200 on both families, and
  `X-Forwarded-Port` was 443. The other instance's hostname on that
  address: 404. On the machine's own IPv4 address, where no instance
  listens, nothing answered on port 443.
- Not recorded: which address a redirected entry point binds, and
  how the per-address UDP rule of §5.1 fits the redirect (§14.2).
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
| A candidate that is no cluster node has no kubelet identity for the lock | It gets a lock identity of its own: a static token as in §6.3, allowed that one object. The lock stays in the cluster (D197, Q9) |
| The built-in providers move addresses and no routes | already owed (`specs/site.md` §10 step 7) |

- Every entry machine serves all the time (D202). A floating
  address reaches one of them: its holder. A `node` address reaches
  its own machine. So an instance on `node` addresses is served by
  all its machines at once, and an instance on floating addresses by
  one at a time, with the others ready.
- `node` addresses are not moved. `floating-ip` has nothing to do for
  an instance that has only those.
- The health of a candidate is the health endpoint of each instance
  on it (§6.1, D203).
- A move drops what is open (§11 item 5).

### 5.4 DNS

Records follow the infrastructure (D204). There are two kinds, with
two owners. `ingress` writes no record and holds no DNS token.

| | (i) Records that are facts of the infrastructure | (ii) Records of one application |
| --- | --- | --- |
| Which | the wildcard and the apex of a zone, pointing at entry machines' own addresses or at floating addresses; proxied or not | a name an HTTPRoute brings at run time, when no wildcard covers it |
| Known | at evaluation | only in the cluster |
| Owner | the infra clan's tofu | external-dns in the cluster, day 2 (D39: never clan-rendered) |
| From | the provider's facts and the `ingress` export | the route's hostnames and its Gateway |
| Token | a DNS token in the infra clan's tooling, never on a machine | a DNS token in the cluster |

With a wildcard record per zone, kind (ii) is not needed: every name
under the zone already resolves, and cert-manager's wildcard
certificate covers it. external-dns is optional.

Kind (i): what `ingress` exports, per entry machine in an instance
(the field `dns` of the export `ingress`, §10.1):

```nix
dns = {
  zones."example.com" = { names = ["*" "@"]; proxied = true; };
  targets = {
    ipv4 = [];
    ipv6 = [{ kind = "node"; address = "2001:db8:0:1::1"; }];
  };
};
# the other instance, on the same machine
dns = {
  zones."example.org" = { names = ["*" "@"]; proxied = false; };
  targets = {
    ipv4 = [{ kind = "floating"; name = "web"; }];
    ipv6 = [{ kind = "floating"; name = "web"; }];
  };
};
```

- The infra clan reads every entry machine's export of an instance.
  For each zone and each name it makes one A record per IPv4 target
  and one AAAA record per IPv6 target, with the proxied flag.
- A `node` target carries the machine's address. A `floating` target
  carries a name only: the infra clan resolves it from its provider
  facts, where the address was assigned.
- Two machines with `node` give two records per name. A floating
  target named by two machines is one record.
- `hostnames` (the setting and every host backend's) is exported too,
  for a name that no wildcard covers.
- A wildcard does not cover the apex: `"@"` is its own record. On
  Cloudflare a wildcard record may be proxied on every plan (§13).
- One stack or two is the infra clan's choice, not this repo's:

| | DNS records in the servers' stack | DNS records in a stack of their own |
| --- | --- | --- |
| For | one plan shows servers and records together; an address and its record change in one apply | a mistake in a DNS plan cannot touch a server; the DNS token is not loaded when servers change |
| Against | every plan loads both providers' tokens; one state holds both | two applies in order (addresses first), and the second reads the first's facts |

Kind (ii): external-dns with an external Traefik. What was read
(§13), and what was not run:

| Claim | Status |
| --- | --- |
| external-dns has Gateway API sources: `gateway-httproute`, `gateway-grpcroute`, `gateway-tlsroute`, `gateway-tcproute`, `gateway-udproute` | verified (its documentation) |
| The record's name comes from the route. Its target comes from the route's parent Gateway: the Gateway's `status.addresses` | verified (its source) |
| The annotation `external-dns.kubernetes.io/target` on the Gateway replaces the status addresses as the target. On a route it is ignored. Before 0.22 the prefix was `external-dns.alpha.kubernetes.io/` | verified (its documentation and source) |
| Traefik writes `status.addresses` only from `statusAddress`: one IP (`ip`), one hostname (`hostname`), or the load balancer status of a named Service (`service`). Without the option it writes none | verified (its documentation and source, v3.8) |
| So with Traefik outside the cluster and no setting, external-dns finds no target and makes no record | follows from the two rows above; not run |
| `statusAddress.ip` holds one address: one family only | verified (its documentation) |
| The whole chain on a real cluster | *(to prove: a field check)* |

- Recommended, when external-dns is wanted: the instance sets
  `gateway.statusAddress` to a hostname that kind (i) owns (for
  example `direct.example.org`, with the instance's A and AAAA
  records). external-dns then makes a CNAME per route to that name.
  Both families work, and a moved address changes one record of the
  infra clan, not every application's.
- The other way: the Gateway's author writes the target annotation.
  It lists addresses by hand, so it goes stale when an address
  changes.
- For a proxied zone the route carries
  `external-dns.kubernetes.io/cloudflare-proxied` (read from routes,
  not from the Gateway).
- The DNS challenge of cert-manager is a third token, in the cluster,
  day-2 (§6.4).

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
| TLS passthrough | A Gateway API TLSRoute or an IngressRouteTCP with `tls.passthrough`, routed by SNI. On one entry point an HTTPS name wins over a passthrough name, and since Traefik 3.8.0 a wildcard HTTPS listener claims every name under it. So where an instance serves passthrough, its HTTPS listeners name exact hostnames; they may share one wildcard certificate (D206) *(to prove: `ingress-l4`)* |
| Forwarded headers | Believed only from `trustedProxies` (`forwardedHeaders.trustedIPs` on each entry point); never the insecure mode. For a CDN instance: the CDN's pinned ranges (D194). Round 2: a forwarded-for header from the trusted range was kept; a forged one from outside was overwritten |
| HTTP/3 | Per entry point; it takes the same UDP port. Only routers with TLS. It survives the port redirect (round 2, §5.2) |
| Layer 4 | TCP and UDP entry points from the declared list. TCP rules know SNI, the client's address and ALPN, never the destination address; UDP has no rule at all. So one UDP entry point, or one TCP entry point without TLS, leads to one backend |
| The access log | JSON, one file per instance. Traefik does not rotate it: logrotate, then `USR1` |
| The internal entry point | One per instance, on a port of its own, never on a public address. It serves the two rows below |
| Health (D203) | `/ping` on loopback: 200 while the process serves, 503 while it shuts down. The address mover (`floating-ip`) asks it for each instance of a candidate; monitoring may too |
| Metrics (D203) | Prometheus metrics per instance, on the machine's site-link address, opened to the scraping machine only (the scrape allowance of `specs/host-services.md`). Labels by entry point and service; by router is off |
| Rate limits (D203) | `limits.rate`: one `rateLimit` middleware per instance, on every HTTP router the service writes and offered to the cluster's routes by name. The source is the client's address: behind a CDN the header's, by the same trust rule |
| Timeouts (D203) | `limits.timeouts`: the read, write and idle timeouts of the instance's entry points. Traefik's defaults: 60 s, none, 180 s |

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
- A namespace is named in the inventory. One that someone labels by
  hand gets nothing (D193, Q3).
- A `cluster` instance never reads every Secret of the cluster (D193,
  Q2). Its Gateways and their certificates live in
  `scope.namespaces`; routes attach from any namespace.
- Found while preparing round 2 (Traefik's source and
  documentation):
  - every instance must list namespace names (the cluster-wide right
    of the table above);
  - a `cluster` instance must be able to list Secrets where its
    Gateways live, or the provider does not sync.
- Round 2: a `cluster` instance whose Secret reading was bound to
  named namespaces synced and served. Not recorded: a route attached
  from a namespace outside them *(to prove: `ingress-entry`)*.
- Round 2, with the real tokens from an entry machine:

| Token | Allowed (200) | Refused (403) |
| --- | --- | --- |
| a `namespaces` instance | its namespace's Secrets | another namespace's Secrets, all Secrets, another namespace's Services |
| a `cluster` instance | all Services | Pods |
| the pool user (§8.3) | Services | Secrets |

`kubectl auth can-i` agreed: 11 of 11 as expected.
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
- How the cluster knows it (D192, Q1): the API server's static token
  file. The kube services render one line per instance, user
  `clan-ingress-<instance>`, group `clan-ingress`. Kubernetes reads
  that file at start only, and a static token never expires (§13): a
  rotation is a new var, then a restart of each API server in turn,
  then of the instance's Traefik.
- Round 2 (k3s, `kube-apiserver-arg token-auth-file`): the file came
  from shared clan vars, one user per instance. The servers were
  deployed one at a time without a reboot; three nodes were `Ready`
  after each. What each token reads: §6.2. A rotation was not
  tested.
- Not a service-account token minted offline (`SPEC.md` §5 refuses
  those), and not a token copied out of the cluster by hand.
- On an entry machine the token is a unit credential of its
  instance's Traefik only. Never in the store.
- The way to the API: a loopback HAProxy in front of the cluster's
  servers, as every node has (D76), one per cluster on the machine.
  Traefik's `endpoint` is that front; `certAuthFilePath` is the
  cluster's server CA (a public var) *(to prove: the API certificate
  is valid for the loopback name)*. Round 2 used it in front of three
  API servers. HAProxy 3.4 refuses a backend named like its frontend.

### 6.4 Certificates

Two paths (D200). They differ in who orders and in how many
certificates there are.

| | Path A: a site in the cluster | Path B: a host backend |
| --- | --- | --- |
| Who issues | cert-manager in the cluster (day-2) | The entry machine's own ACME client (`acme`), or a clan var |
| How many | ONE certificate per name, in ONE Secret | With `acme`: one per entry machine. As a clan var: one |
| Where the key lives | The Secret, in the Gateway's namespace | The machine's state directory, or the machines' credentials |
| How a shard gets it | It reads the Secret through the API, like every other shard | It orders its own, or gets the var |
| What a new shard costs | Nothing: no order, no state | With `acme`: one more order for the same name |
| Bound on shards | None | With `acme`: five (below). As a clan var: none |

- The owner asked whether the rule of Q13 touches cert-manager. It
  does not. Q13 was worded too wide: "one certificate per entry
  machine" is true for path B with `acme` only. On path A ten shards
  serve the same one certificate.
- No ACME store is shared between entry machines (owner,
  2026-12-24). On path A none is needed. On path B every machine
  orders alone.
- The bound of path B is Let's Encrypt's limit on the same set of
  names (§13, read 2026-12-25): "Up to 5 certificates can be issued
  per exact same set of identifiers every 7 days", refilled by one
  every 34 hours, counted over all accounts, with no override. Each
  machine's order for one hostname is the same set. So:
  - up to five entry machines can each get a first certificate in
    one week; `acme` on an instance with more is an evaluation error;
  - a machine that loses its state orders again and spends one of
    the five;
  - a renewal that uses ARI is "exempt from all rate limits"; one
    that does not still counts against the five.
- A host backend on more than five shards, or one that must not
  depend on the limit, takes a clan var (a private CA, or the CDN's
  origin certificate).
- Whether a host backend's router can be served a certificate that
  cert-manager put in a Secret (path A for a host backend) is *(not
  verified)*. It would make path B rare. Round 2 saw it once: a host
  backend answered 200 through the instance with the wildcard
  certificate. How the certificate reached that router was not
  recorded, so it is no rule yet (§14.2).
- The DNS challenge is recommended everywhere: it needs no inbound
  path, so it works behind a CDN, for a wildcard and before the
  address arrives.
- Field test (cert-manager 1.22, a private CA issuer): a Certificate
  named by a listener, and one made by the Gateway annotation
  `cert-manager.io/cluster-issuer`, were both served by Traefik
  outside the cluster. A forced reissue was served again within
  seconds, with no Traefik restart. HTTP/3 worked on it. ACME was not
  tested.
- Round 2: wildcard certificates from the Gateway annotation, for
  both instances' zones, were `Ready` and served. Still no ACME.
- Traps:
  - With the annotation on a Gateway, cert-manager manages the
    certificate of every listener of it. A hand-made Certificate for
    the same Secret then conflicts (field test).
  - cert-manager skips a listener without a hostname, with
    `Passthrough`, or whose Secret is in another namespace (§13).
  - An HTTPS listener needs `certificateRefs` (field test).
  - Gateway API support in cert-manager is off until it is turned on
    (`config.gatewayAPI.enabled`, §13).

The certificate of a CDN instance:

- The CDN's origin certificate is trusted by the CDN only, and may
  hold the wildcard and the apex (§13). It fits an instance that
  nobody else reaches.
- Two ways to hold it: cert-manager with the CDN's issuer
  (`cloudflare/origin-ca-issuer`, a CertificateRequest controller;
  path A), or one clan var. Its page shows the Ingress annotations
  and no Gateway; a Certificate object named by the listener needs no
  annotation *(to prove: a field check)*.
- A public certificate by the DNS challenge works there too.

Mutual TLS toward a client (a CDN instance) has two homes and needs
both closed:

- Host backends and Traefik CRD routes: the `default` TLS options of
  the instance, rendered from `clientAuth`.
- Gateway listeners: Traefik does not apply the `default` TLS options
  to them (§13). The Gateway itself asks for the client certificate
  (`spec.tls.frontend`, a ConfigMap with `ca.crt`). A Gateway that
  leaves it out is open to anyone who reaches the address. Round 2:
  the Gateway API 1.7.0 standard CRD has the field, and Traefik
  enforced it (§12.3). So:
  - `sources` in nftables is the lock that always holds for such an
    instance; the certificate is the second;
  - admission refuses a Gateway of an instance with
    `clientAuth.mode = "require"` that has no `spec.tls.frontend`
    (D198, Q10) *(to prove: `ingress-mtls`; admission was not in
    round 2)*.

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
a deploy swaps them, Traefik's watch loads them. Round 2: a static
web server on another machine, on its private address, declared with
these fields, answered 200 through the instance.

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
  this is access to the host (§13). So it is off by default, and
  Traefik reads a socket proxy that only lists containers, never the
  socket itself (D201, Q14) *(to prove: `ingress-backend`)*.
- Docker and the guards on one machine: `specs/host-services.md` §7.2.

### 7.5 Headscale, the day-one example

| Part | Today (`specs/headscale.md`) | Behind `ingress` |
| --- | --- | --- |
| TLS | Headscale itself, or the machine's nginx (D128) | A third mode, `tls.mode = "ingress"`: Headscale on plain HTTP on loopback or the site link, and the export |
| The certificate | Headscale's ACME, or nginx's | The instance's (§6.4, path B) |
| The client's address | Seen directly, or from loopback's header | From the entry machines' header only |
| The DERP relay (HTTPS, an upgrade) | Served by Headscale | Through Traefik *(to prove: `ingress-backend`; `headscale-nginx` HN04 proved it through nginx)* |
| STUN (UDP 3478) | Served by Headscale | **Not through a proxy** (below) |
| The per-source limit (D124) | nftables on the Headscale machine | CrowdSec and the instance's own limits on the entry machine; the old table would count the entry machine as one source |

- STUN tells a client the address the server sees it from. Behind a
  UDP proxy, or behind Jool, the server sees the entry machine. The
  answer is then wrong for every client and NAT traversal breaks
  without an error. STUN cannot be fronted.
- Decided (D196, Q7): of Headscale, HTTPS only goes through
  `ingress`. The STUN port stays on a public address of the Headscale
  machine itself. How Headscale's relay map names a separate STUN
  address is *(not verified)*.
- The second example is the metrics stack (`specs/host-services.md`
  §9): Grafana behind a hostname, Prometheus and Alertmanager only if
  the owner asks. The `monitoring` service declares the export.

## 8. Jool: a public IPv6 address for every labelled Service

Opt-in, off by default (D188). One Jool per cluster on an entry
machine, whatever the number of instances. Round 2 ran one on each of
two entry machines, each on its own prefix (§8.3).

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
  pods. Field test: two Services made at run time on the same UDP
  port each answered on its own IPv6 address through Jool, from its
  own pods, over all three nodes (5/5/2 and 4/5/3 of 12).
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
  unused pool address through the /96 all timed out. Round 2, with
  kube-proxy on the entry machine (§8.3): the same four kinds timed
  out, 4 of 4.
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
| no cluster node, with kube-proxy (round 2) | kube-proxy as a host service on the entry machine: it balances a pool address over the Service's pods. No provider route | not measured |
| no cluster node, the fallback | one provider route for the pool, to one cluster node; Cilium serves it there on the private card | 2.0 Gbit/s through the 2-vCPU machine |

- The provider's private network is routed through the provider's
  gateway: a machine cannot choose another machine as next hop. So
  ECMP from the entry machine to the nodes needs a tunnel, and a
  tunnel there runs near 1 Gbit/s (field test: 0.82 to 1.13).
  The one route is the price of no tunnel.
- That route is the pool route of D143 and D163: `floating-ip` moves
  it among cluster nodes, with its own lock (§11 item 1).
- Decided (D197, Q8): a probe says whether an entry machine that is
  no node can balance the pool itself, from the EndpointSlices its
  token already reads, with no provider route. If it can, the route
  goes. Until then `floating-ip` moves it.
- The probe's answer (round 2): yes, with kube-proxy 1.37.2 in
  nftables mode as a host service on the entry machine. The provider
  route stays as the fallback.
  - It has no Node object. It logs that it waits for its node, and
    runs.
  - From the entry machine, a pool address answered 9 of 9 over three
    nodes (4/3/2).
  - Through Jool from outside: 15 of 15 on each machine's address
    (9/3/3 and 4/8/3).
  - A Service made at run time answered through the second machine at
    once. Nothing was touched there.
  - Its `/healthz` says 503 though it programs 47 Services:
    unexplained (§14.2).
- What kube-proxy adds to an entry machine: a third token (the pool
  user: Services readable, Secrets refused; §6.2, §10.2) and
  kube-proxy's own nftables tables.
- In round 2 each machine's /96 was a part of its OWN /64: the
  provider routes a server's whole /64 to it. So one Service had two
  public IPv6 addresses, one per entry machine, and nothing of Jool
  had to move. Jool on a floating /64 with kube-proxy: not tested.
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
- Jool's session sync is active/passive only: "Only Active/Passive
  set-ups are supported" (§13). It cannot serve two entry machines
  that both translate. Not planned: a move drops the sessions (§11
  item 5).

## 9. CrowdSec

Built in, on by default (D187). Per machine: one engine and one
firewall bouncer, shared by every instance on it. Per set of entry
machines: one Local API, on one machine (D195, Q6).

| Part | Rule |
| --- | --- |
| Detection | The engine reads every instance's access log. Installed with it: the Traefik collection and the parser `crowdsecurity/syslog-logs` |
| Start order | The engine starts after the access logs exist (field test: it found no file otherwise) |
| Remediation | The nftables bouncer in set-only mode: it fills two sets, the service owns the table, the chains and the rules |
| Where | Prerouting, ahead of Traefik, of Jool and of every forwarded packet. sshd's ports are exempt: a ban never locks the deploy path |
| Sharing | One Local API (`crowdsec.localApi`). Every entry machine's engine sends its alerts there, and every bouncer reads its decisions from there. No second Local API. Shown by hand in round 2 (below) *(to prove in a suite: `ingress-crowdsec`)* |

- The parser rests on the field test alone: without it the engine
  parsed 0 of 21 JSON lines. The Traefik collection's page does not
  list it (§13). A suite must show it again before the rule is
  trusted.
- Field test (CrowdSec 1.8.2, bouncer 0.0.38):
  - a manual ban of a client's IPv4 and IPv6 address refused HTTP on
    both families, HTTP/3, Jool TCP and UDP and a Traefik UDP entry
    point; another client was not affected; all answered again after
    the ban was lifted;
  - detection: a scan for sensitive files, 14 requests, was banned
    within 30 s.
- Round 2 (the Local API on a third machine; an engine and a
  firewall bouncer on entry machines A and B):
  - both engines read and parsed every access-log line (12 of 12,
    51 of 51, 9 of 9);
  - a ban added on A was in B's firewall set 4.5 s later, and the
    client timed out there. Lifting it on B restored service;
  - a scan of 14 sensitive paths that only A saw raised
    `http-sensitive-files` and `http-crawl-non_statics` at the
    shared API. B's set held the ban within 30 s.
- A firewall reload empties the bouncer's sets until the bouncer
  starts again (field test). Decided (§11 item 6): the bouncer is
  restarted after every load of the table, and the gap is open, not
  closed. Round 2, with the restart wired to the reload: after
  `systemctl reload nftables` the ban was missing from the set for
  about 0.5 s.
- While the Local API's machine is away, every bouncer keeps the bans
  it has and learns no new one *(not verified; not tested in round
  2)*. Accepted (D195).
- The Local API takes one listen address (round 2).
- An engine that can reach the Local API can ban any address there
  (upstream's own warning, §13). The Local API listens on the site's
  private link only, and its credentials are clan vars per machine.

Behind a CDN the packet's source is the CDN (D194, Q5):

| | An instance anyone reaches | A CDN instance |
| --- | --- | --- |
| The address CrowdSec judges | the packet's source | the client's address from the CDN's header, which Traefik logs only for `trustedProxies` |
| A ban in nftables | drops the client | cannot work: it would have to drop the CDN |
| Where a ban acts | nftables, ahead of everything | in Traefik: a bouncer plugin that reads the same Local API |
| `crowdsec.remediation` | `"firewall"` | `"plugin"` |

- The plugin is built from a pinned source in external-systems/pkgs
  and loaded as a local plugin. Traefik downloads nothing at start.
- Bans are not pushed to the CDN.
- The plugin was prepared in round 2 and not run. By default it
  fails closed when the Local API is away (`updateMaxFailure`):
  every request is refused. A choice to record (§14.2).
- The firewall bouncer still runs on the machine: its sets hold the
  other instances' clients and guard Jool.

## 10. What it reads, exports and asks of others

### 10.1 Exports

| Export | Scope | Fields |
| --- | --- | --- |
| `ingress` (new, version 1) | entry machine in instance | `instance`, `cluster`, `scope`, `tags`, `addresses` (as declared), `private` (the machine's addresses on the site link, for backends' firewalls and trusted proxies), `hostnames`, `dns` (zones, names, the proxied flag and the targets, §5.4), `gatewayClass`, `ingressClass`, `jool` (`prefix6`, `pool`), `floating` (what moves as one unit, §5.3), `health` (each instance's endpoint, for the mover), `metrics` (the scrape target) |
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
| The identity | One line per instance in the API servers' static token file, from the shared var (§6.3, D192). One more for an entry machine that is no node and is a `floating-ip` candidate: allowed the lock object only (D197, Q9). One more for kube-proxy on an entry machine that runs Jool (the pool user, §8.3): Services readable, Secrets refused |
| RBAC | The roles and bindings of §6.2, in the bundle. The named namespaces exist and carry the label |
| CRDs | Gateway API (standard channel) and Traefik's, pinned artifacts of external-systems/pkgs, in the bundle. Only when an `ingress` instance names the cluster; a cluster without one stays as it is (D199, Q12) |
| The GatewayClass | One per instance, in the bundle. Gateways and routes are never rendered |
| A firewall row | The API port on the servers for the entry machines that are no member, by address (`specs/kube.md` §11.1) |
| The pod gate | A pod admits an instance's entry machines when it, or its namespace, is labelled `clan.lol/ingress-<instance>=allow`, never by `clan.lol/outside=allow` (D193, Q4). Today a machine that is no node is `world`, and `clan.lol/outside=allow` would open the pod to everyone, on an `hcloud` site to the internet at its public IPv6 address |
| The Jool pool | `externalTrafficPolicy: Cluster` allowed for Services of that pool, and the entry machines in its source ranges (§8.3) |
| Admission | A Gateway or an IngressRoute of an instance's class only in the instance's namespaces. A Gateway of an instance with `clientAuth.mode = "require"` only with `spec.tls.frontend` (D198, Q10) |

This changes `SPEC.md` §3.2 and §5 for a host proxy and its CRDs
(D182). Cilium stays networking only (D1): its Gateway API and
ingress controller stay off.

### 10.3 Other services

| Service | Change |
| --- | --- |
| `floating-ip` | §5.3. It asks each instance's health endpoint (D203) |
| `site` | An entry machine that is no node is a `host` of the site (`specs/site.md` §3). The pool route is the site's (D162, D163) |
| `lib/guards` | The entry tables are guard tables: the lock, `sources`, the bouncer's chains. `ingress` forwards nothing but Jool's pair; it sets no forwarding sysctl itself |
| `headscale`, `monitoring` | The export, and a mode without their own TLS (§7.5). `monitoring` scrapes each instance's metrics |
| external-systems/pkgs | The pins: Traefik, CrowdSec, both bouncers (the firewall one and the Traefik plugin's source), Jool, the CRDs, and the CDN's ranges as named sets (D194) |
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
   On an entry machine with kube-proxy (§8.3), kube-proxy does 4 and
   5 on the machine itself: it picks a pod.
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
| 1 | The pool route: one provider route to one cluster node. That node dead, every Jool Service is dark until the route moves | Closed where the entry machine runs kube-proxy (round 2, §8.3): it balances the pool itself and no provider route exists. The price: a third token on the machine and kube-proxy's nftables tables. Also absent where the entry machine is a cluster node. Left, bounded, on the fallback: `floating-ip` moves the route among nodes (D143: about 8 s plus the provider). *(to prove: `ingress-jool`; a lost cluster node on the kube-proxy path has no figure yet)* |
| 2 | All ingress and its replies pass one machine's network limit | Left, stated: Traefik layer 4 ran at 2.4 to 2.5 Gbit/s and Jool at 2.0 through the 2-vCPU machine, 35 % CPU; the server type's network was the limit (field test). Ways out: a larger entry machine, an entry machine that is a node, the bypass path (§10.4) |
| 3 | The token on an internet-facing machine | Narrowed: one token per instance, read-only but status; Secrets in named namespaces only; rotation by a var (§6.3). A thief of a `namespaces` token reads those namespaces' Secrets, Services and routes. A thief of a `cluster` token reads every Service, EndpointSlice, ConfigMap and route of the cluster, and Secrets in the instance's named namespaces only (D193). He reaches every pod the entry machine reaches, with or without the token. Round 2 measured the three tokens' reach (§6.2). An IngressRoute may name a Service in another namespace only when `allowCrossNamespace` is on: it stays off |
| 4 | No detection for layer 4 behind Jool: the app logs a private address | Left, narrowed: bans made elsewhere still act there (the sets are ahead of Jool). Planned: per-source rate limits in nftables on the /96, as `headscale` has (D124), and CrowdSec reading the firewall's log of them *(not verified)*. An app that needs the client's address uses the bypass path |
| 5 | Jool sessions and Traefik connections drop when the addresses move | Left, stated. HTTP clients retry; long-lived TCP and UDP sessions break once per move. Planned moves are drained first (`floating-ip`, R15d). Jool's session sync is not planned (§8.3) |
| 6 | The bouncer's sets are empty after a firewall reload | Decided: the bouncer restarts after every load of its table and fetches every decision again; the gap fails **open** for bans only (about 0.5 s in round 2; to measure in `ingress-crowdsec`). Failing closed would drop every site at every deploy. The lock, `sources` and the guards never fail open: they are static rules under the verifier |
| 7 | Traefik is on the path of everything of its instance: one bad dynamic object or file can break all its sites | Narrowed by instances: a tenant's instance breaks the tenant only. Files are checked at build time. Traefik keeps its last valid configuration when a provider hands it a bad one *(not verified)*. A cluster-scoped instance stays one blast radius: who may write a Gateway of its class is admission's, by namespace (D198) |
| 8 | IPv4 scarcity: two instances cannot share a port on one IPv4 address | Left, stated: an IPv4 address per instance that needs 443 on IPv4, or the instance is IPv6-only (behind a CDN that speaks IPv4 to clients: §3.1), or the sites share one instance |
| 9 | An entry machine that is also a cluster node: its public link is a Cilium device there (the entry kind `local`), and Cilium answers LoadBalancer addresses and NodePorts ahead of any socket and of nftables | Narrowed by a rule: an address of an instance is in no LB-IPAM pool of the cluster (an evaluation error), and NodePort Services and pod host ports are refused already (`specs/kube.md` §11.3). With the entry kind `ecmp` the uplink is steered into the edge VRF: `ingress` and `edge` on one uplink is an evaluation error until a suite shows it. *(to prove: `ingress-entry-node`)* |
| 10 | STUN and every protocol that reports the client's address break behind a proxy or NAT64 (§7.5) | Closed by a rule: such a port is not fronted; it stays on the backend's own address or takes the bypass path |
| 11 | A banned client behind a CDN cannot be dropped in nftables (§9) | Closed by a rule (D194): the ban acts in Traefik, through the pinned plugin. Left: the banned client's requests still reach Traefik and cost a TLS session each *(to prove: `ingress-crowdsec`)* |
| 12 | Mutual TLS of a Gateway is the Gateway author's to ask for (§6.4) | Narrowed twice: `sources` in nftables always holds, and admission refuses such a Gateway without `spec.tls.frontend` (D198). Round 2 showed both locks by hand, without admission (§12.3) *(to prove: `ingress-mtls`)* |
| 13 | A CDN's ranges and its shared client certificate prove "from the CDN", not "from my zone": another customer of the CDN can reach the origin through it | Closed by the zone's own client certificate, which tells the account apart (§3.1, D205) *(to prove: a field check with the real CDN)* |
| 14 | A pinned list of the CDN's ranges goes stale | Left, stated: a new range is refused until the pin is bumped and deployed. It fails closed. The CDN lists a range before it uses it (§13) |

Also true, and not a hole of this design: the hop from Traefik to a
pod is plain HTTP on the provider's private network unless the pod
serves TLS.

## 12. Comparison and evidence

### 12.1 The ways in (the field test, one cloud site)

| Way | Who serves | The client's address | Protocols | Speed in | When a node dies |
| --- | --- | --- | --- | --- | --- |
| `ingress`, Traefik | every node's pods, by pod address | a header (HTTP); lost on layer 4 | HTTP 1.1, 2, 3, gRPC, TLS, declared TCP and UDP ports | 2.4 to 2.5 Gbit/s through the 2-vCPU machine | not measured (with all nodes up: 15 of 15, spread 5/5/5) |
| `ingress`, Jool | every node's pods, through Cilium | lost | TCP, UDP, ICMP, IPv6 clients only | 2.0 Gbit/s through that machine (the fallback route; with kube-proxy: not measured) | with kube-proxy on the entry machine: no figure yet. On the fallback, the pool route's node: hole 1 |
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

"Round 2" in the second column: the second round (§12.4). Everything
here was shown by hand, once. No row has a suite yet.

| Claim | Field test (2026-12-24 and 25, by hand) | VM suite | Not proven |
| --- | --- | --- | --- |
| Traefik 3.8.0 outside the cluster reads Gateway API 1.7.0 objects and balances to pod addresses | 15 of 15 each for HTTP/1.1, 2 and 3; spread 5/5/5 | none | |
| On a floating IPv4, a fixed IPv6 address and a random address of the routed /64 | yes | none | |
| The client's address as a header, both families | yes | none | |
| cert-manager 1.22 with a private CA: its Secrets served, and served again after a reissue, with no Traefik restart | yes, within seconds | none | ACME; the DNS challenge; the CDN's origin issuer |
| Jool: two Services made at run time on the same UDP port, each on its own IPv6 address, each from its own pods; nothing changed on the entry machine | 5/5/2 and 4/5/3 of 12 over three nodes | none | |
| The lock | four kinds of address timed out | none | under attack, with a control |
| Bulk in the same location through the 2-vCPU entry machine | Traefik layer 4 TCP 2.4 to 2.5 Gbit/s; Jool 2.0 Gbit/s; 35 % CPU | none (a VM proves no speed) | a larger machine; another location |
| CrowdSec: a ban refuses HTTP, HTTP/3, Jool and layer 4 | yes | none | the reload gap's length |
| CrowdSec detection | a sensitive-files scan of 14 requests banned within 30 s | none | the parser `crowdsecurity/syslog-logs` in a second run |
| Memory of one instance | 519 MB of 3.8 GB used on the machine | none | several instances |
| Two entry machines, both active (round 2) | Both instances on A and on B; the instance on `node` addresses answered 760 of 760 on both machines during the move below | none | a dead machine |
| A move of the floating addresses (round 2) | Both addresses re-assigned from A to B in place by the infra tool, probed 5 times a second: IPv4 1 failed of 1315 (dark 1.6 s), IPv6 0 of 1318. Nothing was done on B | none | a move by `floating-ip`; failover with a dead machine; the Jool unit |
| Two instances with different scopes on one machine (round 2) | Each its own Traefik process, GatewayClass, ports and log, on both machines; both Gateways `Programmed`, routes `Accepted` | none | one instance's bad object leaving the other alone |
| An instance on a floating IPv4 and a /80 of a floating IPv6 /64, ports 80 and 443 redirected by nftables to its own ports (round 2) | 9 of 9 on the IPv4, on a fixed IPv6 and on a random IPv6 of the range, spread 3/3/3; HTTP/1.1, HTTP/2 and HTTP/3 code 200 on both families; `X-Forwarded-Port` 443; the plain HTTP listener answers; the other instance's hostname there: 404 | none | |
| Forwarded headers by trust (round 2) | From the trusted range: kept. Forged from outside: overwritten | none | a real CDN's header |
| The static token as a clan var, its RBAC, what a thief reads (round 2) | Token file on the API servers from shared clan vars, one user per instance; servers deployed one at a time, no reboot, three nodes `Ready` after each. The real tokens: §6.2; `kubectl auth can-i` 11 of 11 | none | a rotation |
| Mutual TLS on a Gateway listener, `spec.tls.frontend` (round 2) | On each machine's own IPv6 address, IPv6 only. With the client certificate: 9 of 9 on each machine, spread 3/3/3; HTTP/2 works. No certificate: the handshake is refused (curl exit 56). A stranger's certificate: refused (exit 58). From outside the allow-list: timeout (the firewall). Nothing answers on the machine's own IPv4 port 443 | none | admission; HTTP/3 there timed out (not prepared): not offered |
| Mutual TLS with a real CDN; its ranges; an IPv6-only origin behind it | | none | all of it |
| Wildcard certificates from the Gateway annotation, both zones (round 2) | `Ready` and served; a private CA | none | ACME; the DNS challenge |
| One shared CrowdSec Local API, an engine and a bouncer per entry machine (round 2) | Lines parsed: 12/12, 51/51, 9/9. A ban made on A was in B's set 4.5 s later; lifted on B, service returned. A scan of 14 paths seen by A only: B's set held the ban within 30 s | none | while the Local API is away |
| The reload gap (round 2) | The ban was missing from the set for about 0.5 s after `systemctl reload nftables` | none | under load |
| A ban in Traefik by the plugin | prepared, not run | none | all of it |
| A host backend through the file provider (round 2) | A static web server on a third machine, private address: 200 through the instance, with the wildcard certificate | none | a health check; a deploy that swaps the files |
| Headscale behind Traefik; the Docker provider | | none | all of it |
| The entry machine balancing the Jool pool itself, with no provider route (round 2, the probe of D197) | kube-proxy 1.37.2 (nftables mode) as a host service, no Node object: 9 of 9 over three nodes (4/3/2) from the entry machine. Through Jool on a /96 of each machine's own /64, from outside: 15 of 15 on each machine (9/3/3 and 4/8/3). A Service made at run time answered through the second machine at once | none | its `/healthz` 503; speed; a lost node; Jool on the floating /64 |
| The lock, with kube-proxy on the entry machine (round 2) | A ClusterIP, a pod address, a node address and an unused pool address: 4 of 4 timed out | none | under attack, with a control |
| The Ingress provider (round 2) | An Ingress with the class annotation was served by the scoped instance | none | an IngressClass object; its status |
| TLS passthrough by a TLSRoute (round 2) | FAILED: the route is `Accepted`, the connection is terminated with the wildcard certificate and answers 404 (the listener shares its port with an HTTPS listener whose hostname is the wildcard). The cause, and by hand on Traefik 3.8.3 with the file provider: beside the rule `Host(**.dev.test)` the passthrough name got Traefik's certificate; beside `Host(echo.dev.test)` it got the backend's, with ALPN `h2` and `http/1.1` | none | the exact-hostname form through a Gateway |
| external-dns with the external Traefik | | none | all of it (read in documentation and source only, §5.4) |
| Per-instance metrics, limits, the health endpoint as the mover's check | | none | all of it |
| Jool's session sync | | none | not planned (active/passive only) |

### 12.4 Round 2 of the field test (2026-12-25)

The setup, by hand, on a Hetzner Cloud project:

| Part | What ran |
| --- | --- |
| Entry machines | A and B: 2 vCPUs each, no cluster nodes |
| Cluster | k3s, three nodes, IPv4 only; Cilium with native routing; pod routes by the provider's cloud controller |
| On the entry machines | Traefik 3.8.0 (two instances each), CrowdSec 1.8.2, Jool 4.1.15, kube-proxy 1.37.2 in nftables mode, HAProxy as the loopback front of the three API servers |
| In the cluster | Gateway API 1.7.0 (standard channel), cert-manager 1.22 with a private CA |
| Other machines | One with a static web server (the host backend); one with the CrowdSec Local API |

Its results are rows of §12.3. Found wrong, or not working:

| Finding | State |
| --- | --- |
| TLS passthrough by a TLSRoute on a port shared with a wildcard HTTPS listener | Explained: an upstream regression of 3.8.0 (issue 14484, the fix 14642 open on 2026-12-25). The rule until it ships: exact hostnames on the HTTPS listeners (D206) |
| HTTP/3 to the mutual-TLS instance timed out | It was not prepared, and a CDN does not use it to an origin (§13). Not offered there |
| kube-proxy's `/healthz` says 503 while it programs 47 Services | Unexplained. Open (§14.2) |

Design facts found while preparing (read in Traefik's source and
documentation; the run confirmed them where it applies):

- A Gateway listener binds to ONE entry point, chosen by port (§3.2).
- Every instance must list namespace names; a `cluster` instance must
  be able to list Secrets where its Gateways live (§6.2).
- A scoped instance's Ingress provider needs the class annotation
  (§3.2).
- The CrowdSec Traefik plugin fails closed by default when the Local
  API is away (§9).
- HAProxy 3.4 refuses a backend named like its frontend (§6.3).
- CrowdSec's Local API takes one listen address (§9).

Not tested in round 2:

- the CrowdSec Traefik plugin behind a CDN (prepared, not run);
- failover with a dead machine (only a planned move ran);
- Jool on the floating /64;
- ban sharing while the Local API is down;
- a real CDN, ACME, external-dns;
- more than one cluster node lost.

## 13. Upstream facts this design leans on

Read on 2026-12-24; the rows on external-dns, `statusAddress`,
Let's Encrypt, metrics, the health check, the rate limit, timeouts,
the CDN's ranges, origin certificates and wildcard records on
2026-12-25. They move to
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
| Traefik's Gateway provider, `statusAddress`: `ip` is "copied to the Gateway `status.addresses`, and currently only supports one IP value (IPv4 or IPv6)"; `hostname` is copied the same way; `service` copies a Service's load balancer status. In the source (`gatewayAddresses`), with no `statusAddress` it returns no address | the Gateway provider page above; github.com/traefik/traefik, tag v3.8, `pkg/provider/kubernetes/gateway/kubernetes.go` |
| external-dns, Gateway API sources: `gateway-httproute`, `gateway-grpcroute`, `gateway-tlsroute`, `gateway-tcproute`, `gateway-udproute`. "Gateway annotations: Only `external-dns.kubernetes.io/target` is read from Gateway resources"; "All other annotations (hostname, ttl, controller, provider-specific) are read from Route resources" | kubernetes-sigs.github.io/external-dns/latest/docs/sources/gateway-api/ |
| external-dns takes the target from the Gateway's target annotation when it is set, and otherwise from every entry of the Gateway's `Status.Addresses` of type IP or hostname | github.com/kubernetes-sigs/external-dns, branch `master` on 2026-12-25, `source/gateway.go` |
| external-dns: "Releases before v0.22.0 used `external-dns.alpha.kubernetes.io/`". Its Traefik CRD source needs the target annotation: those objects have no address in their status | kubernetes-sigs.github.io/external-dns/latest/docs/annotations/annotations/ |
| Let's Encrypt: "Up to 5 certificates can be issued per exact same set of identifiers every 7 days", it "refills at a rate of 1 certificate every 34 hours", "We do not offer overrides for this limit". Also 50 certificates per registered domain every 7 days and 300 new orders per account every 3 hours. "Renewals coordinated by ARI offer the unique benefit of being exempt from all rate limits"; another renewal still counts against the exact-set limit. Page last updated August 5, 2026 | letsencrypt.org/docs/rate-limits/ |
| Traefik metrics: `metrics.prometheus.entryPoint` (default `traefik`), labels by entry point and service on by default, by router off | doc.traefik.io/traefik/reference/install-configuration/observability/metrics/ |
| Traefik's health check: `/ping` returns 200 `OK`; `ping.entryPoint` (default `traefik`); `terminatingStatusCode` 503 during a graceful stop | doc.traefik.io/traefik/reference/install-configuration/observability/healthcheck/ |
| Traefik's `rateLimit` middleware: `average` per `period` with `burst`; the source is the remote address by default, or an `ipStrategy` over `X-Forwarded-For`, or a header | doc.traefik.io/traefik/reference/routing-configuration/http/middlewares/ratelimit/ |
| Entry point timeouts: `transport.respondingTimeouts` `readTimeout` 60 s, `writeTimeout` 0, `idleTimeout` 180 s by default. `forwardedHeaders.insecure`: "only for tests purposes" | the entry points page above |
| The CDN's ranges: "Cloudflare's IP ranges do not change frequently"; "they are added to our list of IP ranges before being put into production"; "Allowlisting them does not prove that a request passed through your zone or its security rules" | developers.cloudflare.com/fundamentals/concepts/cloudflare-ip-addresses/ |
| Origin certificates: "These certificates only encrypt traffic between Cloudflare and your origin server"; a name may be a wildcard of one level; the apex and the first-level wildcard are included by default; with proxying off "site visitors may see untrusted certificate errors" | developers.cloudflare.com/ssl/origin-configuration/origin-ca/ |
| "Customers on all plans can create and proxy wildcard DNS records." "A wildcard record applies only when no exact record exists at the queried name." | developers.cloudflare.com/dns/manage-dns-records/reference/wildcard-dns-records/ |
| "Origin CA Issuer is a cert-manager CertificateRequest controller for Cloudflare's Origin CA feature." Its page shows Ingress annotations and no Gateway | github.com/cloudflare/origin-ca-issuer |
| On one entry point `Router.ServeTCP` takes an HTTPS match on any name but `*` before a TCP-TLS match. Since v3.8.0 the Gateway provider makes a router with the wildcard of each HTTPS listener, so a passthrough name under it is terminated. Open on 2026-12-25 | github.com/traefik/traefik, tag v3.8.3, `pkg/server/router/tcp/router.go`; issue 14484; pull request 14642 |
| Kubernetes' static token file: `--token-auth-file`; "tokens last indefinitely, and the token list cannot be changed without restarting the API server". Client certificates cannot be revoked | kubernetes.io/docs/reference/access-authn-authz/authentication/ |
| A RoleBinding grants in one namespace, a ClusterRoleBinding in the cluster | kubernetes.io/docs/reference/access-authn-authz/rbac/ |

Not found in the pages read, so *(not verified)*: see §14.

## 14. Settled, and what is still open

### 14.1 The fourteen questions: all answered yes (owner, 2026-12-25)

The questions keep their numbers; rules in this spec cite them.

| Q | The rule the owner accepted | Decision | Where |
| --- | --- | --- | --- |
| 1 | The token is a static token of the API server, a shared clan var, one user per instance; a rotation restarts the API servers one by one | D192 | §6.3 |
| 2 | A `cluster` instance reads Secrets only in named namespaces; if Traefik cannot watch that way, its Gateways and certificates live there and routes attach from other namespaces | D193 | §6.2 |
| 3 | Namespaces are named in the inventory; the kube services set the label; a hand-made label gets nothing | D193 | §6.2 |
| 4 | Pods open to an instance by that label, never by `clan.lol/outside=allow` | D193 | §10.2 |
| 5 | Behind a CDN, bans act in Traefik through a bouncer plugin pinned in external-systems/pkgs; not at the CDN | D194 | §9 |
| 6 | One machine runs the shared CrowdSec Local API; while it is away bans are kept and no new one is shared; no second Local API | D195 | §9 |
| 7 | Headscale's STUN port is not fronted; only its HTTPS goes through `ingress` | D196 | §7.5 |
| 8 | A probe decides whether an entry machine that is no node balances the pool itself; until then `floating-ip` moves the route | D197 | §8.3 |
| 9 | An entry machine that is no node gets a lock identity of its own for `floating-ip`; the lock stays in the cluster | D197 | §5.3 |
| 10 | Admission says who may write a Gateway or an IngressRoute of an instance's class, and refuses a Gateway without `spec.tls.frontend` where the instance requires a client certificate | D198 | §10.2 |
| 11 | The first build: k3s, a site of kind `hcloud`, an entry machine that is no node | D199 | §15 |
| 12 | The Gateway API and Traefik CRDs are in the bundle only when an instance names the cluster | D199 | §10.2 |
| 13 | As asked, too wide. Corrected: a certificate per entry machine only for a host backend with `acme`, and only there more than five shards is refused. cert-manager's path has one certificate and no bound | D200 | §6.4 |
| 14 | The Docker provider reads a socket proxy that only lists containers | D201 | §7.4 |

Also settled that day, with no question number:

| Rule | Decision | Where |
| --- | --- | --- |
| An instance is active on 1 to n entry machines, on `node` addresses, floating addresses or both; the entry `"node"` names no address | D202 | §3, §5.1 |
| A CDN instance: forwarded headers believed only from the CDN's ranges; the ranges in the firewall and the client certificate as two locks; the ranges pinned in external-systems/pkgs and changed by a bump, never fetched at run time | D194 | §3.1 |
| Per instance: Prometheus metrics, rate limits and timeouts, a health endpoint the address mover uses | D203 | §6.1 |
| One shared CrowdSec Local API, a bouncer on each entry machine | D195 | §9 |
| DNS: infrastructure records by the infra clan's tofu from the export; application records by external-dns, optional | D204 | §5.4 |

### 14.2 Open

For the owner:

1. Answered (owner, 2026-12-25): the zone's own client certificate
   (D205).
2. Answered for the owner's infra clan: a DNS stack of its own (§5.4).
   Another clan may choose otherwise.
3. The CrowdSec Traefik plugin while the Local API is away: it
   fails closed by default (`updateMaxFailure`, §9). Closed, or open?
   No recommendation yet: the plugin has not run.

Not known until a probe or a suite says:

4. Whether a route attaches from a namespace outside those whose
   Secrets a `cluster` instance reads (§6.2). The instance itself
   worked in round 2.
5. What a bouncer does while the shared Local API is away (§9).
   Sharing itself worked in round 2.
6. The whole external-dns chain with an external Traefik (§5.4): read
   in documentation and source, never run.
7. ACME through cert-manager, and the CDN's origin issuer with a
   Gateway (§6.4).
8. Whether a host backend's router can use a certificate from a
   Secret (§6.4). Seen once in round 2; how is not recorded.
9. Layer-4 detection behind Jool: rate limits in nftables and
   CrowdSec reading the firewall's log (hole 4).
10. How fast a CDN stops using a dead origin address, and that it
    reaches an origin with AAAA records only (§3.1).

Not verified in any page read:

11. Was: a TLSRoute in `Passthrough` mode. Tried in round 2 and
    failed: now item 17.
12. That one bad file or object leaves Traefik's last valid
    configuration in place.
13. That the bouncer loads every active decision at its start.
14. That Jool documents the ephemeral port clash (the field test
    found it).
15. How Headscale's relay map names a STUN address.
16. That the parser `crowdsecurity/syslog-logs` is needed: the field
    test alone says so (§9).

Found by round 2, not solved:

17. TLS passthrough by a TLSRoute: explained, with a rule until
    upstream's fix ships (D206, §12.4). To prove through a Gateway.
18. kube-proxy on an entry machine: `/healthz` says 503 while it
    programs 47 Services and serves (§8.3).
19. The CrowdSec Traefik plugin: prepared, never run (§9).
20. The redirect (§5.2): which address a redirected entry point
    binds, how the per-address UDP rule of §5.1 fits it, and how an
    instance's ports are numbered.
21. Jool per entry machine (§8.3): how `jool.prefix6` names a /96 of
    each machine's own /64, and Jool on a floating /64 with
    kube-proxy.

## 15. Build plan

Each step is one PR: the spec's lines first, then the code, then the
suite. A suite's marker is its name in upper case with `_OK`
(`INGRESS_ENTRY_OK`). The provider in a suite is the stand-in of
`k3s-native-hcloud`.

| # | Step | Suite | Only a real provider proves |
| --- | --- | --- | --- |
| 1 | external-systems/pkgs: Traefik, CrowdSec, the firewall bouncer, the Traefik bouncer plugin's source, Jool and the CDN's ranges pinned; the Gateway API and Traefik CRDs as artifacts; airgap images none (host packages) | none (pkgs checks) | |
| 2 | The export interfaces `ingress` (with `dns`) and `ingress_backend`; the address entries `node` and `floating:<name>`; the evaluation errors of §4.3 | nix-unit `ingress` | An infra clan's records made from the export |
| 3 | Role `entry`, one instance, an entry machine that is no node: the token, the RBAC, the loopback API front, the instance's own ports and the nftables redirect of 80 and 443, Gateway API over HTTP/1.1, 2 and 3, pod addresses, the pod gate; a thief's reach measured with the token | `ingress-entry` | HTTP/3 through the provider's network; the provider's pod routes to a machine that is no node |
| 4 | Certificates: cert-manager's Secrets, a reissue, the annotation trap, a Secret outside the scope refused | `ingress-certs` (a private CA; an ACME test server for the DNS challenge) | A public ACME issuer |
| 5 | Several instances on one machine and in one cluster: classes, scopes, `node` and floating addresses side by side, one instance's bad object leaves the other alone; per instance metrics, limits and the health endpoint | `ingress-instances` | |
| 6 | The export `ingress_backend`, the role `backend`: a systemd service and a declared container, on the entry machine and on another machine of the site; Headscale behind Traefik with its relay; the firewall rows | `ingress-backend` | NAT traversal with the STUN port left on the backend |
| 7 | CrowdSec: detection from two instances' logs with and without the parser, a ban on every path, the shared Local API over two machines and while it is away, a ban by the plugin behind a trusted proxy, the reload gap measured, sshd exempt | `ingress-crowdsec` | |
| 8 | Mutual TLS and `sources`: a client without the certificate, one from outside `sources`, a forged header from outside `trustedProxies`, a Gateway without `spec.tls.frontend` refused by admission; the pinned range sets | `ingress-mtls` | The CDN's real certificate and ranges; an IPv6-only origin |
| 9 | Jool: the mapping, the lock under attack with controls, two Services on one port, kube-proxy on the entry machine with its token (first), the pool route and its move (the fallback), the exempted traffic policy | `ingress-jool` | The provider's route to one node and how long a move takes; speed |
| 10 | Layer 4 and passthrough: IngressRouteTCP, IngressRouteUDP per address, TLS passthrough beside exact HTTPS hostnames (D206), the Ingress provider | `ingress-l4` | |
| 11 | Two entry machines, both active: an instance on `node` addresses served by both; `floating-ip` moves the IPv4 addresses, the prefix and the pool route as one unit, by the health endpoints; loss measured; a drain | `ingress-two-entries` | The real move times; that the provider takes the addresses from the new holder at once |
| 12 | An entry machine that is a cluster node (hole 9) | `ingress-entry-node` | |
| 13 | The hostile suite: scans of an entry machine's public addresses, the token stolen, a hostile tenant in a scoped instance, a forged sender on the private link | `ingress-hostile` | Whether the provider drops a forged sender on its public network |
| 14 | rke2 twins; the kind `lan` | `rke2-ingress-entry` and on | |

The first build (D199, Q11): k3s, a site of kind `hcloud`, an entry
machine that is no node. Steps 12 and 14 follow. Round 2 did not
change the order. It changed what three steps hold: step 3 (own
ports and the redirect), step 9 (kube-proxy first, the route as the
fallback) and step 10 (TLS passthrough, D206).

Field checks stay by hand until D120's scripts exist: throughput, the
move, ACME, the CDN, external-dns.
