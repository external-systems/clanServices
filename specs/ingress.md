# ingress: the public front door on entry machines

The design of the `ingress` clan service (D182 to D214).

- Status: steps 2 to 7 of the build plan, and most of step 8 (one
  cluster), (§15) are `built`: Traefik in
  front of host services with no cluster (nix-unit `ingress`, VM suite
  `ingress-host`), Headscale and MDMesh as its first consumers
  (`headscale-ingress`, `mdmesh`), several instances and CrowdSec
  (`ingress-instances`, `ingress-crowdsec`), and layer 4 (`ingress-l4`). The rest is `planned`. Parts were tried by
  hand on a real provider (the field test, two rounds); §12 says which.
- Decisions (`specs/decisions.md`): D182 to D191 are what the owner
  settled on 2026-12-24. D192 to D204 are the owner's answers of
  2026-12-25 to the fourteen questions this spec asked (Q1 to Q14;
  §14 keeps their words) and to seven more points. D207 to D212 are
  what the owner settled later that day: no Jool and no kube-proxy, a
  service that is whole without Kubernetes, layer 4 by address, who
  makes which Kubernetes object, certificates per hostname, and a
  wider backend export. D213 says where a middleware is defined,
  D214 how logins and the dashboard work.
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

## 0. Since the tailnet (D300)

Every cluster is on the clan's tailnet, and there `entry.cluster` is
refused: public Services go through `edge`
(`specs/tailnet-services.md` §6). What this file says about **one machine in
front of a cluster** (§3.2, §3.3, §6.2 to §6.6, §10.2, steps 8 to 11 of
§15) is code that stays, with no suite today. It was proven on the service
`site`, which is gone. Host services, layer 4, CrowdSec and its `reader` and
`bouncer` (§9.1) are in use and tested.

## 1. Goals and non-goals

`ingress` is the public front door, run as host services on entry
machines. It works with no Kubernetes at all: it fronts systemd
services and containers of any clan service that exports a backend
(§7). A cluster is one more kind of backend (D208). With one, `ingress`
is a companion of the kube services (`k3s`, `rke2`).

| Goal | How |
| --- | --- |
| A public site keeps one stable address | The instance listens on addresses that `floating-ip` or netif makes arrive (§5) |
| HTTP, HTTP/2, HTTP/3, gRPC, TLS passthrough | One Traefik process per instance (§3) |
| Many layer-4 listeners, also on one port number | One listener per public address and port (§8) |
| Kubernetes, systemd and Docker backends behind one door | Kubernetes providers, and one export for everything else (§7) |
| The blast radius is a choice | 0 to n instances, each with its own scope, addresses, token and log (§3) |
| Bad clients are dropped before any service sees them | CrowdSec: a bouncer on every entry machine, one shared Local API (§9) |
| Certificates with and without a cluster | Each hostname has a source: ACME on the entry machine, a clan var, or cert-manager in the cluster (§6.4) |
| A site behind a CDN admits the CDN only | Two locks: the CDN's ranges in the firewall and the CDN's client certificate (§3.1) |
| DNS follows the infrastructure | An export that an infra clan turns into records (§5.4) |

When to use which (D239 to D244, planned: the direction, not yet the
default of the code):

| What | Service |
| --- | --- |
| A service outside Kubernetes (systemd, a container) | `ingress` |
| A cluster's apps | `edge`, with a proxy in the cluster (Envoy Gateway) |
| A site whose NixOS router keeps internet traffic off the nodes | `ingress` on the router |
| A need for the client's address on any protocol | `edge` (`specs/tailnet-services.md` §6) |

Non-goals:

- No change to `edge`. Both may serve one cluster, on different
  addresses.
- No in-cluster proxy. Traefik is a host service. Envoy Gateway and
  any other in-cluster controller stay day-2.
- No DNS records. They are the infra clans' and, for names made at
  run time, external-dns's on day 2 (§5.4).
- No application object: a route, a Certificate and an Issuer are
  written by whoever owns the site (GitOps), never by Nix. The one
  Gateway of an instance is Nix's by default (§6.5).
- No traffic between the clan's machines. That is the tailnet's.
- No NAT64 and no kube-proxy, in any form (D149, D207).

## 2. Words

| Word | Meaning |
| --- | --- |
| Entry machine | A machine that takes public traffic for an instance. It may be a cluster node or not |
| Instance | One clan instance of `ingress`: one Traefik process on one entry machine, with its own addresses, token, routes and log |
| Scope | What an instance may read in the cluster: named namespaces, or the whole cluster |
| `node` | In `addresses`: the own address of whichever entry machine runs the instance (§5.1) |
| CDN instance | An instance that only a CDN's proxy may reach (§3.1) |
| Entry point | A Traefik listener: an address, a port, TCP or UDP. Static: a restart to add one |
| Backend | A host service on any clan machine that asks to be fronted, by export (§7) |
| Host backend | A backend that is no Kubernetes object: a systemd service or a container |
| Bypass path | A public Service that does not pass an entry machine (§10) |

## 3. Roles and the instance model

| Role | A machine that | Exports |
| --- | --- | --- |
| `entry` | runs the instance's Traefik and takes its public traffic | `ingress` |
| `backend` | runs host services that no clan service opens for an instance (D218). It reads its own machine's `ingress_backend` exports and renders the machine's side (§7.3) | nothing |
| `reader` | is outside a cluster and reads the access logs of proxies in it (§9.1) | `ingress_logs` |
| `bouncer` | drops who is banned and runs no engine (§9.1) | nothing |

- 0 to n instances per clan, per cluster and per machine (D183).
- An instance reads one cluster (`cluster`), or none. With none it
  needs nothing of Kubernetes: no token, no API front, no CRD, no
  export of a kube service (D208).
- **Known limitation: one instance reads one cluster, never two**
  (D208). Traefik's static configuration holds one Gateway API
  provider and one CRD provider, each with one
  API endpoint (§13). So: one instance per cluster, and as many
  instances on a machine as there are clusters (§3.3).
- Every instance may front host backends, with or without a cluster.
- **One machine serves an instance** (D256); a second one is an
  evaluation error. A machine that dies takes its instances with it.
  An address that must outlive its machine is an `edge` entry with
  `floating-ip`, and what it leads to runs in the cluster.
- Several instances share one machine when their addresses differ
  (§5.2). Each has port numbers of its own; nftables maps the public
  ports to them. Everything global is named by the instance: the unit
  `ingress-<instance>`, its user, its state directory, its log, its
  vars, its nftables sets.
- What is per machine, not per instance (one of each, whatever the
  number of instances): the CrowdSec engine and its firewall bouncer
  (§9).
- What every instance has of its own (D203): Prometheus metrics, rate
  limits and timeouts, a health endpoint (§6.1).

### 3.1 The worked example: two instances on one entry machine

The owner's two instances (D194), with placeholder zones.

| | `cdn` | `direct` |
| --- | --- | --- |
| Zone | `example.com`, behind a CDN's proxy | `example.org`, DNS only |
| Scope | the whole cluster | one namespace |
| Addresses | `node`, IPv6 only: no IPv4 at the origin | an IPv4 and an IPv6 address of its own |
| DNS (§5.4) | `*.example.com` and the apex, proxied: one AAAA | `*.example.org` and the apex, not proxied: one A and one AAAA |
| Who connects | the CDN's proxy only | anyone |
| Lock 1 | `sources`: the CDN's ranges, in nftables | none |
| Lock 2 | mutual TLS: the CDN's client certificate (authenticated origin pulls) | none |
| The server certificate | the CDN's origin certificate: only the CDN trusts it (§6.4) | a public certificate from cert-manager, the DNS challenge, wildcard |
| The client's address | from the CDN's header, believed only from the CDN's ranges (`trustedProxies`) | the packet's source |
| Bans (§9) | in Traefik, by the pinned bouncer plugin | in nftables |
| HTTP/3 | off at the origin: the CDN does not speak it to an origin (§13). Clients still get it from the CDN. Round 2: HTTP/3 to the mutual-TLS instance timed out (it was not prepared there) | on |

```nix
# inventory, both instances on the entry machine e1
ingress-cdn.roles.entry = {
  machines.e1 = {};
  settings = {
    cluster = "prod";
    scope.kind = "cluster";
    scope.namespaces = ["gateways"];          # where its Secrets are read
    addresses.ipv6 = ["node"];
    sources = ["set:cloudflare"];              # lock 1
    trustedProxies = ["set:cloudflare"];
    clientAuth = { mode = "require"; ca = "<the CDN's origin-pull CA, PEM>"; };
    http3.enable = false;
    crowdsec.remediation = "plugin";
    dns.zones."example.com" = { names = ["*" "@"]; proxied = true; };
  };
};
ingress-direct.roles.entry = {
  machines.e1 = {};
  settings = {
    cluster = "prod";
    scope.kind = "namespaces";
    scope.namespaces = ["shop"];
    addresses.ipv4 = ["203.0.113.50"];
    addresses.ipv6 = ["2001:db8:f::50"];
    dns.zones."example.org" = { names = ["*" "@"]; proxied = false; };
  };
};
```

- The two never meet: `cdn` binds each machine's own IPv6 address,
  `direct` binds two more. No address and port is in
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
- Round 2 (§12.3): both instances ran on one machine, each
  with its own Traefik process, GatewayClass, ports and log, and
  mutual TLS on the Gateway of `cdn`. No real CDN was in the test.

### 3.2 Several instances reading one cluster

How an instance finds its own objects in a cluster that several
instances read (§13, Traefik 3.8):

| Provider | The selector | Default here |
| --- | --- | --- |
| Gateway API | `gatewayClass` (one GatewayClass name), `gateways` (named Gateways), `namespaces` | GatewayClass `ingress-<instance>` |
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
    public one (`ingress-entry`, IE02).
- Kubernetes Ingress objects are read by no instance (D257).

### 3.3 Several clusters behind one machine

| The clusters' sites use | How |
| --- | --- |
| different public addresses | One instance per cluster, each with its own addresses. Nothing is shared but the machine |
| one public IPv4 address | A front instance holds the address and port 443. It passes TLS through by hostname to the instance of each cluster (`behind.instance`), which ends it (D215) |

**Built** (`ingress-clusters`, IK01 to IK16):

- The instance of a cluster names its front, not the other way round.
  The front learns the hostnames by export: those of the listeners, the
  host sites, the dashboard, and `behind.hostnames` for names only an
  IngressRoute has. An exact name goes before another
  cluster's wildcard (IK06).
- The front dials the instance's own HTTPS port on loopback, with the
  PROXY protocol: access log, bans and pods have the client's address
  (IK07, IK12). The instance believes that header from loopback only
  (IK09). Any program on the entry machine could write it.
- IPv6 never needs a front: each instance takes its own address of the
  prefix, beside the front (IK01, IK08).
- `sources` of an instance would be avoided through a front that lets
  others in: an evaluation error. So are a front behind a CDN whose
  `trustedProxies` the instance does not have, a front with
  `clientAuth`, and a front behind another front.
- Only HTTPS is handed on. No HTTP/3 (the instance would offer it at
  the front's address), no other entry point, no certificate check of an
  issuer over port 443: evaluation errors.
- The front is one process: when it is down, the shared address is down
  for every cluster (IK15). A cluster that is away takes no other with
  it (IK13).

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
| `addresses.ipv6` | `[]` | The same, or one prefix (a routed /64) |
| `entryPoints.<name>` | `web` 80, `websecure` 443 with HTTP/3 | `{ port; protocol = "tcp" or "udp"; http3 = false; addresses = null; idle = 30; }`. The declared list of §3: a deploy and a restart to add one. `port` is the public port; Traefik listens on a port of the instance's own (§5.2). `addresses` (`null`: all of the instance's) binds the listener to some of them, so two listeners may have one public port (§8) |
| `providers.gateway.enable` | `true` | Gateway API: HTTPRoute, GRPCRoute, TLSRoute, TCPRoute |
| `providers.gateway.gatewayClass` | `"ingress-<instance>"` | The GatewayClass the instance serves |
| `providers.crd.enable` | `true` | IngressRoute, IngressRouteTCP, IngressRouteUDP, Middleware, TLSOption |
| `providers.docker.enable` | `false` | Containers on this machine only, by label (§7.4) |
| `tags` | `[]` | Names a backend may ask for instead of the instance's name (§7.1) |
| `portBase` | `18000` | Where the instance's own ports count from (§5.2) |
| `middlewares.<name>` | `{}` | A Traefik middleware as its file provider writes it (§7.7) |
| `logins.<name>` | `{}` | `{ user = "admin"; prompt = false; }`: a password middleware the service makes whole (§7.8) |
| `dashboard` | off | `{ enable; hostname; login = "admin"; sources = []; }`: Traefik's dashboard behind a login (§7.8) |
| `middlewareSecrets` | `[]` | Secret files a middleware reads: prompted clan vars, credentials of the unit (§7.7) |
| `hostnames` | `[]` | Names of Kubernetes sites that no wildcard covers, for the DNS export (§5.4). Host backends add their own |
| `dns.zones.<zone>` | `{}` | `{ names = ["*" "@"]; proxied = false; }`: the records of the instance's addresses in that zone (§5.4). `ingress` only exports this |
| `gateway.enable` | `true` with a `cluster` | The kube services render the instance's one Gateway (§6.5). `false`: whoever owns the sites writes it |
| `gateway.namespace` | the first of `scope.namespaces` | Where that Gateway lives |
| `dnsTokenSecret` | `null` | `{ namespace = "cert-manager"; name = "ingress-dns-token"; key = "token"; }`: the Secret with cert-manager's DNS token, from a clan var (§6.5) |
| `gateway.listeners.<name>` | `{}` | `{ hostname; tls = "terminate" or "passthrough"; secret; certificate = "cluster" or "var"; }`: its TLS listeners. The plain HTTP listener is always there |
| `gateway.annotations` | `{}` | Annotations of that Gateway: cert-manager's makes the certificate of every listener that ends TLS (§6.4) |
| `gateway.statusAddress` | `null` | **Built** (`ingress-gitops`, IO13). A hostname Traefik writes into every Gateway's status, for external-dns (§5.4) |
| `sources` | `[]` | CIDRs, or `"set:<name>"` for a range set pinned in external-systems/pkgs, admitted to the instance's addresses, in nftables. Empty: anyone |
| `trustedProxies` | `[]` | CIDRs or a set, whose `X-Forwarded-For` and `X-Forwarded-Proto` Traefik believes; the client is the last address in it. Empty: nobody's. Must lie inside `sources` when that is set |
| `http3.enable` | `true` | HTTP/3 on UDP port 443. A CDN does not speak it to an origin |
| `clientAuth.mode` | `"off"` | `"require"`: Traefik requires and verifies a client certificate on every HTTPS site; TLS passthrough is then an evaluation error. A layer-4 entry point has `sources` only |
| `clientAuth.ca` | `null` | The CA certificates clients are verified against (PEM text: public, no secret) |
| `acme` | `null` | `{ email; challenge = null; dnsProvider = null; server; }`: Traefik's own ACME client on each entry machine (§6.4). `challenge = "dns"` needs a provider and a token |
| `certificates.default` | `"acme"` | The source of a host backend's certificate: `"acme"` or `"var"` (§6.4) |
| `certificates.names.<hostname>` | `{}` | The source for one hostname or one wildcard, instead of the default. An exact name wins over a wildcard |
| `crowdsec.enable` | `true` | The machine runs CrowdSec and its bouncer (§9). False on one instance of a machine and true on another is an evaluation error |
| `crowdsec.localApi` | `null` | The machine that runs the shared Local API (D195). `null`: every machine its own, bans are not shared |
| `crowdsec.never` | `[]` | Addresses and networks that are never banned |
| `crowdsec.neverFor.<hostname>` | `{}` | Addresses and networks whose requests to that site never count towards a ban (D259) |
| `crowdsec.location.enable` | `false` | Alerts name the country and the network of the address (D259) |
| `crowdsec.community.enable` | `false` | Bans the addresses of CrowdSec's community blocklist too (D262) |
| `crowdsec.community.share` | `false` | Reports whom the hub's own rules caught, which earns the longer list (D263) |
| `crowdsec.remediation` | `"firewall"` | `"plugin"` for a CDN instance: bans act in Traefik (§9). An instance with `trustedProxies` and `"firewall"` is an evaluation error |
| `limits.rate` | `null` | `{ average; period; burst; }` per client (an IPv4 address or an IPv6 /64), over all HTTP sites of the instance. `null`: none |
| `limits.timeouts` | Traefik's | `{ read; write; idle; }` of the instance's entry points: every site on them. A backend that needs more says so (§7.1) |
| `metrics.enable`, `metrics.sources` | `true`, `[]` | Prometheus metrics of this instance (§6.1), and who may scrape them. No source: loopback only |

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
- An option of the cluster side (`scope`, `providers.gateway`,
  `gateway`, `certificates` with `"cluster"`) set on an instance
  without a `cluster`.
- Two entry points of an instance with one public port and an address
  in common; an entry point address the instance does not hold.
- `clientAuth.mode = "require"` without a CA; `trustedProxies` outside
  `sources`; `trustedProxies` set with `crowdsec.remediation =
  "firewall"`; a range set that the pin does not hold.
- `"node"` in a family the machine has no own public address in;
  `"floating:<name>"` that no `floating-ip` instance names.
- A host backend's hostname with no certificate source: `acme` unset
  and no entry in `certificates.names`.
- `acme` with `challenge` `http` or `tls-alpn` and a wildcard name, or
  `sources` set (§6.4); `challenge = "dns"` without a provider.
- More than one entry machine (D256).
- A backend that names an instance or a tag nobody has; a backend no
  entry machine can reach by the rule of §7.2; two backends with one
  hostname and one path on one instance; a backend whose
  `readTimeout` is longer than the instance's; an extra port whose entry point the
  instance does not declare; two backends on one UDP entry point, or
  on one TCP entry point without TLS (§7.1).
- An `ingress_backend` export on another machine that neither opens
  its ports itself nor has the role `backend` (§7.3).
- `addresses` left empty on a machine that may hold a floating address
  (D224).
- An entry machine that is a cluster node, where §11 item 9 says so.
- `scope.kind = "cluster"` with an empty `scope.namespaces`: no
  certificate could be read, and an empty list means every Secret to
  Traefik.

## 5. Addresses

### 5.1 One shape

An entry of `addresses.ipv4` or `addresses.ipv6` is one string:

| Entry | Means | Resolved from |
| --- | --- | --- |
| `"node"` | the own public address, in that family, of whichever entry machine runs the instance. No address is written | the machine's netif settings, at evaluation, per machine |
| an address or a prefix | exactly that | nothing |

- The two mix in one list.
- An address is an address, whoever makes it arrive (D183):

| The address is | Who makes it arrive | `ingress` does |
| --- | --- | --- |
| the machine's own | netif | binds it |
| a routed IPv6 prefix | netif | accepts the whole prefix with one `local` route in table `local`, and binds what it needs |

- Field test 2026-12-24: one `local` route accepts the whole routed
  prefix. A socket bound to one address of it needs
  `net.ipv6.ip_nonlocal_bind=1`; a wildcard listener does not.
  `ingress` sets the sysctl and writes the route through IfState
  (`specs/netif.md`: the one static renderer, D61).
- UDP entry points are bound per address, never to the wildcard:
  a wildcard UDP socket answers from the wrong source on a floating
  address (field test 2026-12-24; run H1b found
  the same).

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
- **Built** (step 3): the ports count from `portBase` (18000): +0 HTTP,
  +443 HTTPS and HTTP/3, +90 health on loopback, +91 metrics, +500 and on the
  others. They listen on every address; the firewall admits redirected
  packets only (`ct status dnat`). Two instances on one machine need
  two bases, an evaluation error names the clash.
- The redirect works for the machine's own requests too: a service on
  the entry machine reaches its own public hostname. Loopback itself is
  never redirected.
- Listening on every address (`0.0.0.0`, `[::]`) is for the only
  instance on a machine. It is what an instance without `addresses`
  does, so a machine that is not configured by netif can run one.
- IPv4 is scarce (§11 item 8): two instances that both need port 443
  on IPv4 need two IPv4 addresses. On IPv6 each instance takes its own
  address of the prefix.

### 5.3 Floating addresses

`floating-ip` moves none of `ingress` (D256). It moves entries of
`edge` between the servers of a cluster (`specs/floating-ip.md`).

- A provider's floating address may be written in `addresses` when it
  is assigned to the machine for good. Nothing moves it.
- A machine that may hold an `edge` entry and has an instance too needs
  written `addresses`, or the instance would answer at that entry
  (D224).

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
| So with Traefik outside the cluster and no setting, external-dns finds no target and makes no record | run by hand (2026-12-27, external-dns 0.22, dry run) |
| `statusAddress.ip` holds one address: one family only | run by hand (2026-12-27, Traefik 3.8): a list of two gives none, and beside `hostname` only the address is written |
| `statusAddress.hostname` gives a CNAME per route | run by hand (the same day, dry run) |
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
service here. Every port it binds is above 1024, so it holds no
capability at all. Its user is a fixed one, not a `DynamicUser`: the
log readers of §9 need a file they can be let into. Certificates and
middleware secrets are credentials (`LoadCredential`).

| Part | Rule |
| --- | --- |
| Static configuration | Rendered by Nix: entry points, providers, the access log. A change restarts the unit, in place (`stopIfChanged = false`): a site was dark for 3.1 s, and 11.0 s with NixOS' default of stop, activate, start (§12.5) |
| Dynamic configuration | The cluster's objects (run time) and one directory of files (§7). A deploy that adds a site or a middleware changes the files and reloads the unit (`SIGHUP`): the same process, no connection drops (suite `ingress-host`, IG22) |
| Load balancing | Straight to pod addresses (`nativeLBByDefault` false): Traefik balances, no second hop through a Service address |
| TLS termination | Certificates from Secrets (§6.4) or from files. TLS 1.2 at least, and `sniStrict`: a name the instance does not serve gets no certificate and no answer |
| TLS passthrough | A Gateway API TLSRoute or an IngressRouteTCP with `tls.passthrough`, routed by SNI. On one entry point an HTTPS name wins over a passthrough name, and since Traefik 3.8.0 a wildcard HTTPS listener claims every name under it. So where an instance serves passthrough, its HTTPS listeners name exact hostnames; they may share one wildcard certificate (D206). Shown through a Gateway on 3.8.3 (§12.5). Host sites are free of this: their wildcard is a `HostRegexp`, which claims no name, and a name under it is passed through (`ingress-l4`, IL16) |
| Forwarded headers | Believed only from `trustedProxies` (`forwardedHeaders.trustedIPs` on each entry point); never the insecure mode. For a CDN instance: the CDN's pinned ranges (D194). Round 2: a forwarded-for header from the trusted range was kept; a forged one from outside was overwritten |
| HTTP/3 | Per entry point; it takes the same UDP port. Only routers with TLS. It survives the port redirect (round 2, §5.2) |
| Layer 4 | TCP and UDP entry points from the declared list. TCP rules know SNI, the client's address and ALPN, never the destination address; UDP has no rule at all. So one UDP entry point, or one TCP entry point without TLS, leads to one backend service, which may have many servers (§8) |
| The access log | JSON, one file per instance. Traefik does not rotate it: logrotate, then `USR1` |
| The internal entry point | One per instance, on a port of its own, never on a public address. It serves the two rows below |
| Health (D203) | `/ping` on loopback: 200 while the process serves, 503 while it shuts down. The address mover (`floating-ip`) asks it for each instance of a candidate; monitoring may too |
| Metrics (D203) | **Built** (`ingress-instances`): `/metrics` on `portBase` + 91, on loopback, or open to `metrics.sources` only. Labels by entry point and service; by router is off. Planned: the scrape allowance of `specs/host-services.md`, so that `monitoring` finds it by itself |
| Rate limits (D203) | **Built** (`ingress-instances`): `limits.rate` is one middleware, `instance-rate`, first on every HTTP router the service writes, so a login's bcrypt is behind it. The client is the packet's source; IPv6 counts by /64, because one client has a whole /64. Planned: the cluster's routes take it by name, and behind a CDN the client is the header's, by the same trust rule (step 10) |
| Timeouts (D203) | **Built** (`ingress-instances`): `limits.timeouts`, the read, write and idle timeouts of the instance's entry points. Traefik's defaults: 60 s, none, 180 s |

### 6.2 Scope and RBAC

Kubernetes RBAC binds a role in one namespace or in the whole cluster.
It has no selector by label. So "readable only in namespaces labelled
for the instance" is built from named namespaces:

| `scope.kind` | The identity may read | Bound by |
| --- | --- | --- |
| `namespaces` | In each of `scope.namespaces`: Services, EndpointSlices, Secrets, ConfigMaps, Gateways, routes, Traefik objects. In the cluster: GatewayClasses and the list of namespaces | One RoleBinding per namespace; one small ClusterRole |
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
- Round 2 said that a `cluster` instance whose Secret reading was bound
  to named namespaces synced. **Wrong, corrected 2026-12-26**: its token
  also had a cluster-wide binding for Secrets, and `kubectl auth can-i
  list secrets -A` answers yes for it.
- Round 2, with the real tokens from an entry machine:

| Token | Allowed (200) | Refused (403) |
| --- | --- | --- |
| a `namespaces` instance | its namespace's Secrets | another namespace's Secrets, all Secrets, another namespace's Services |
| a `cluster` instance | all Services | Pods |

`kubectl auth can-i` agreed: 11 of 11 as expected.
- **Built** for `namespaces` (`ingress-entry`, IE08 to IE10, IE12): the
  token reads its namespaces and writes nothing. It may not `get` one
  Secret, only list them. A namespace `kube-*` is an evaluation error.
- **Built** for `cluster` (`ingress-gitops`). Traefik 3.8.3 lists
  Secrets in every namespace it watches and waits for that list, so as
  it is it needs the right to all of them. The Traefik of
  external-systems/pkgs has one setting more, `secretNamespaces`
  (D222): routes from everywhere, Secrets from `scope.namespaces`.

**What GitOps does alone with `scope.kind = "cluster"`** (D221), with no
deploy and in one run of Traefik (IO01 to IO04, IO10, IO12):

| Wanted | Written in the cluster |
| --- | --- |
| a namespace joins | its label `clan.lol/ingress-<instance>=allow`. It opens its pods to the entry machines and lets its routes attach. Without the label the next request finds no route of the Gateway API; the pods, and with them an IngressRoute, shut 9 to more than 30 s later (IO11) |
| a new domain | a ListenerSet with the instance's Gateway as its parent, in a namespace that joined. Its listeners name the instance's own ports (`portBase` + 443 for HTTPS), and its routes come from its own namespace or from those with the label |
| its certificate | a Secret in one of `scope.namespaces`. A ListenerSet of another namespace names it with a ReferenceGrant there. A Secret elsewhere is never read, and harms no other site (IO05) |
| a route | an HTTPRoute with the ListenerSet as its parent, or an IngressRoute with `tls: {}`, which takes the certificate by its name |

With mutual TLS the listeners of a ListenerSet ask for the client's
certificate too: it is a setting of the Gateway (Traefik's source; not
in a VM test).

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
  servers, one per instance (`ingress-<instance>-api`, port `portBase`
  + 92). It asks each server's `/readyz` with the instance's own token,
  so no client certificate of the cluster is on the entry machine.
  Traefik's `endpoint` is that front; `certAuthFilePath` is the
  cluster's server CA (a public var) (the API certificate names
  127.0.0.1: `ingress-entry`). Round 2 used it in front of three
  API servers. HAProxy 3.4 refuses a backend named like its frontend.

### 6.4 Certificates

Each hostname has one source (D211). A site in the cluster always
takes its Secret; a host backend takes the instance's default or its
own entry in `certificates.names`.

| | `acme` | `var` | `cluster` |
| --- | --- | --- | --- |
| Who issues | Traefik's own ACME client on the entry machine | Nobody at run time: a clan var, prompted or generated | cert-manager in the cluster (day-2) |
| For | host backends, no cluster needed | a CDN's origin certificate, a private CA | sites in the cluster |
| How many | one per entry machine and name | one | ONE per name, in ONE Secret |
| Where the key lives | the instance's state directory | the entry machines' credentials | the Secret, in the Gateway's namespace |
| What a new shard costs | one more order for the same name | nothing | nothing |
| Bound on shards | five (below) | none | none |

`cluster` is not offered to a host backend. Its certificate would be an
object of the cluster, and a host site never depends on one (D213): an
entry machine that starts while the cluster is away would have none.
One certificate for both sides is a clan var: the listener says
`certificate = "var"`, the host site's name has the source `var`.

Which ACME challenge, and does the entry machine need a DNS token
(D211)?

| The instance | Challenge | A DNS token on the entry machine |
| --- | --- | --- |
| Exact hostnames, no `cluster` | `http`, on port 80 | no |
| Exact hostnames, with a `cluster` | `tls-alpn`, on port 443 | no |
| A wildcard name | `dns` | yes, always |
| Behind a CDN's proxy, or with `sources` | `dns`, or a `var` | with `var`: no |

- The DNS token is a clan var, a credential of that instance's unit
  only, and may edit the one zone only. A delegated challenge zone
  narrows it further *(not verified: Traefik's client with a CNAME)*.
- What Traefik does on a machine that does not hold the floating
  address (how often it orders and fails, and whether that spends an
  issuer's limit) is *(not verified; to prove: `ingress-two-entries`)*.
  Until then such an instance gets an evaluation warning, and `dns` or
  `var` is the safe choice for it.
- **Traefik does not try again by the clock.** It asks for a missing
  certificate when its configuration changes; a reload of the same
  files is skipped as unchanged (read in 3.8.3's source). A site deployed before its DNS points at the machine would
  stay without a certificate. So the service has a timer
  (`ingress-<instance>-acme-retry`): while a name is missing it changes
  a file that means nothing and reloads. Four times an hour for two
  hours, then one in two hours, after a day once a day: Let's Encrypt
  allows five failures per name an hour and 1,152 in a row (suite
  `ingress-host`, IG29).
- **A wrong name fails once with `http`, and without end with
  `tls-alpn`** (D258). Traefik orders the missing names again at every
  change of its configuration. A certificate that arrives is one, and so
  is the temporary certificate of the port 443 check, put there and
  taken away around each order: the suite saw about 40 orders of one
  wrong name in two minutes. The check over port 80 changes nothing. An
  instance with a `cluster` keeps `tls-alpn`, because Traefik answers
  its own check ahead of every route and would take cert-manager's path
  (D229). There, point DNS at the machine first: a name corrected later
  can take an hour or more.
- Where the source is the cluster, the DNS token of cert-manager's
  challenge is in the cluster and never on an entry machine (§6.5).

- The owner asked whether the rule of Q13 touches cert-manager. It
  does not. Q13 was worded too wide: "one certificate per entry
  machine" is true for `acme` only. With cert-manager ten shards
  serve the same one certificate.
- No ACME store is shared between entry machines (owner,
  2026-12-24). Every machine orders alone.
- The bound of `acme` is Let's Encrypt's limit on the same set of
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
- Round 2 saw a host backend answer with a certificate from a Secret.
  Why: Traefik has one store of certificates for all its providers and
  picks by name (3.8.3's source). It is no source for a host site
  (above), and it is a limit (§6.6).
- For cert-manager the DNS challenge is recommended: it needs no
  inbound path, so it works behind a CDN, for a wildcard and before
  the address arrives.
- Field test (cert-manager 1.22, a private CA issuer): a Certificate
  named by a listener, and one made by the Gateway annotation
  `cert-manager.io/cluster-issuer`, were both served by Traefik
  outside the cluster. A forced reissue was served again within
  seconds, with no Traefik restart. HTTP/3 worked on it. ACME was not
  tested.
- Round 2: wildcard certificates from the Gateway annotation, for
  both instances' zones, were `Ready` and served. Still no ACME.
- **Built** (`ingress-certs`, IR01 to IR09): `gateway.annotations`
  carries the annotation. A wildcard by ACME over DNS, with the token
  from the clan var, and a Certificate written by hand for an
  IngressRoute are served outside the cluster. Both Secrets deleted:
  cert-manager makes them anew and Traefik serves them with no restart.
- **Port 80 and ACME over HTTP** (D229; `ingress-certs`, IR08, IR09). A
  tenant's own domain is ordered over HTTP: nobody here may write its
  zone. The issuer asks on port 80 for a name that has no certificate
  yet, so a redirect to HTTPS ends the order. An instance with a cluster
  and without mutual TLS therefore redirects by a router of its own, for
  every path but `/.well-known/acme-challenge/`. That router outranks
  every priority a route of the cluster may ask for: an IngressRoute on
  the entry point `web` is still redirected. cert-manager's solver needs
  `serviceType: ClusterIP`: its default, NodePort, is refused by the
  cluster (`clan-service-sources`). All other instances keep
  the redirect of the entry point, which has no exception.
- Traps:
  - With the annotation on a Gateway, cert-manager manages the
    certificate of every listener of it. A hand-made Certificate for
    the same Secret then conflicts (field test). A listener with
    `certificate = "var"` beside the annotation is an evaluation error.
  - The annotation asks for the listeners' names only. With the exact
    hostnames of D206 it makes no wildcard certificate: that one is a
    Certificate written by hand, for a Secret of its own (§12.5).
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
  (`cloudflare/origin-ca-issuer`, a CertificateRequest controller), or
  one clan var. Its page shows the Ingress annotations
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
    (D198, Q10).

**Built** (`ingress-mtls`, IM01 to IM08), on both families and by
HTTP/1.1, 2 and 3:

- `sources` is in the redirect of the public ports: another address
  gets nothing on any port, with the right certificate too (IM04). The
  machine's own requests are exempt (IM08).
- The host sites, an IngressRoute and an HTTPRoute refuse a client with
  no certificate and one of another CA of the same name (IM02, IM03).
- A router without `tls` was served in plain text on port 443, past the
  client certificate (shown). The entry point now gives every router
  TLS (IM05). Port 80 only redirects.
- The kube services write the CA into the ConfigMap
  `ingress-<instance>-client-ca` of each namespace. Admission takes no
  other text there, no Gateway without it, no `perPort` exception, no
  fallback, and no `tls.options` or passthrough on 443 (IM06). With
  the ConfigMap deleted the Gateway is closed, not open (IM07).

**One mode per instance** (D230). There is no list of hostnames that are
let in without a certificate. The open and the closed names would share
an address and a port, so `sources` could not hold in the firewall,
which sees no hostname. A Gateway asks for the client's certificate per
port, never per hostname. And Traefik falls back to the default TLS
options when two routes disagree about one name. Two instances, each on
its own address, have none of this (§3.1).

### 6.5 Who makes which Kubernetes object

Only for an instance with a `cluster` (D210). "The kube services"
render from the `ingress` export into their bundle; `ingress` itself
writes nothing to a cluster.

| Object | Made by |
| --- | --- |
| The Gateway API and Traefik CRDs, the GatewayClass, the RBAC of the token, the namespace labels, the admission rules | the kube services, always |
| The instance's one Gateway | the kube services by default; `gateway.enable = false` hands it to GitOps |
| Routes, Certificates, Issuers, cert-manager, external-dns | GitOps, never Nix |
| The Secret of a cert-manager certificate | cert-manager |
| A Secret with a certificate from a clan var (a CDN's origin certificate) | the kube services, only when asked |
| A Secret with the DNS token for cert-manager's challenge | the kube services, only when asked |

- Why the Gateway is Nix's: its listeners must name the instance's own
  port numbers (§3.2), which only the service knows. And the service
  then writes `spec.tls.frontend` from `clientAuth` itself (§6.4).
- The rendered Gateway: one HTTP listener, and one TLS listener per
  `gateway.listeners` entry. Routes attach from the instance's
  namespaces only.
- A Gateway is an object other controllers write to: its status is
  Traefik's. The bundle does not fight over it: a new apply leaves the
  status, and the site up (`ingress-entry`, IE05).
- The namespaces and the CRDs do not carry the label by which the
  bundle's writer prunes: when an instance goes they stay, because
  everything inside them would go too.
- Upstream's CRD file is applied as it is, not parsed in Nix.
- The two Secrets widen D35 (no application secret in a clan var) by
  two named kinds: `gateway.listeners.<name>.certificate = "var"` and
  `dnsTokenSecret`. Their values are clan vars on the clusterInit server
  only. A unit there (`<distro>-<cluster>-ingress-secrets`) writes them
  before the bundle makes the Gateway: never through the store or a
  command line. It brings a deleted one back when it runs, and takes
  away its own that nobody asks for any more (`ingress-entry`, IE26 to
  IE28).
- The DNS token's namespace may not be one the instance reads: that is
  an evaluation error, and the entry machine gets 403 (IE27).

### 6.6 What a cluster's object may not take

Traefik trusts whoever writes its objects: a route may take any
hostname at any priority, and name services and certificate resolvers
of another provider. The entry machine has sites of its own, so (D198):

| What | How it is kept |
| --- | --- |
| Its sites' hostnames | Their routers start at priority 1000000000, and no object may ask for as much. No object may name one either: on 443 a TCP route comes before every HTTPS site, whatever its priority |
| Its services and Traefik's API (`<name>@file`, `api@internal`) | The Gateway provider allows no namespace to name one. The CRD provider has one switch for middlewares and services together, and middlewares are wanted (D213): the admission rules refuse the services |
| Its certificate account | `certResolver` is refused: a cluster's certificate is a Secret |
| Its default TLS options and certificates | `defaultTLSResourcesNamespace` is a name no namespace can have, and an object called `default` is refused |
| Its entry points | A TCP or UDP route takes only those no host service uses. On 443 it names one exact hostname |
| The one Gateway | With `gateway.enable`, a second Gateway of the class is refused |

- One ValidatingAdmissionPolicy per instance and kind, bound to the
  namespaces labelled for the instance (`ingress-entry`, IE24: 21
  hostile objects refused, 7 ordinary ones taken). The names in it come
  from the export, so **a new host site needs a deploy of the cluster's
  servers too**. Until then its priority protects it, and a TCP route
  for that name is not refused.
- With `scope.kind = "cluster"` Traefik reads the objects of every
  namespace, whether it joined or not. So there the policies are bound
  to all of them, and an object of the instance's class in a namespace
  without the label is refused (IO09: 12 hostile objects refused, 4
  ordinary ones taken). Routes of somebody else's Gateway and objects of
  another class pass. A TraefikService that names Traefik's own API is
  refused everywhere: written before its namespace joins, it would be
  there afterwards.
- A ListenerSet may not name a host site, pass a name through that
  covers one, use a port of the entry machine's, or take routes from
  every namespace.
- Not kept: an IngressRoute stays in Traefik when its namespace loses
  the label. Its pods are shut, so it answers with an error, and its
  hostname is taken until the object is gone.
- The priority holds without the rules (IE25).
- Not kept: an EndpointSlice written by hand may hold any address, and
  Traefik connects to it. Kubernetes refuses loopback and link-local
  ones only. So who may write EndpointSlices in an instance's namespace
  can reach what the entry machine reaches. The same is true of an
  in-cluster proxy.
- Not kept: a certificate. Traefik has one store for all providers and
  takes, among those that hold a name, the last in the order of their
  names. So a Secret in an instance's namespace with a certificate for a
  host site's name can displace the site's own: clients then refuse the
  site until the route that names the Secret is gone (IE29). It breaks
  the site; it reads nothing, because nobody trusts that certificate.
  No option of Traefik parts the two. Where the namespaces' writers are
  not trusted that far, the host sites get an instance of their own.
- Collisions between two namespaces' objects are excluded with
  `safeNaming`.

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
  path = "/";                    # the part of the site it serves
  port = 8085;
  address = null;               # null: by the rule of §7.2
  network = null;               # null: by the rule of §7.2
  protocol = "http";            # http, https, h2c, tcp, udp
  tls = "terminate";            # terminate, passthrough
  healthPath = "/health";       # null: no active check
  readTimeout = null;           # seconds a request may take to arrive
  middlewares = [];             # the instance's, in this order (§7.7)
  failedLogin = null;           # { path; status; }, for CrowdSec (§9.3)
  instance = null;              # an instance's name, or
  tag = "public";               # a tag an instance carries
  entryPoint = null;            # tcp and udp: the entry point it takes
};
```

| Field | Default | Meaning |
| --- | --- | --- |
| `hostnames` | `[]` | The names the instance routes to this backend. Empty with `tcp` or `udp` only |
| `path` | `"/"` | A path prefix. Several endpoints share one hostname when their paths differ; the longest one wins |
| `port` | `0` (unset: an evaluation error) | Where the service listens |
| `address` | `null` | An address to dial instead of the one §7.2 finds: a name, or an address no export knows |
| `network` | `null` | The network the entry machines reach it over, by the name of its instance (§7.2) |
| `protocol` | `"http"` | How Traefik speaks to it |
| `tls` | `"terminate"` | `"passthrough"`: the service holds its own certificate; routed by SNI |
| `healthPath` | `null` | An HTTP path Traefik checks every 2 s; an unhealthy server takes no request. Every change of the configuration starts the checks over with all servers up, so a dead one can get requests for about 2 s then. At 10 s, a name whose certificate kept failing over port 443 changed the configuration so often that a dead server was never taken out (`ingress-host`, IG10) |
| `readTimeout` | `null` | Seconds a whole request may take to arrive (a large upload). Traefik has this limit per entry point, 60 s by default, not per site: so it is compared with `limits.timeouts.read`, and a longer one is an evaluation error that names the option. The operator widens it for every site of the instance, or gives the backend an instance of its own |
| `middlewares` | `[]` | The instance's middlewares a request passes, in this order (§7.7) |
| `failedLogin` | `null` | How a failed login looks in the access log, for a site that does not answer 401 or 403: a POST to a path that contains `path`, answered with `status` (§9.3). HTTP that Traefik terminates only |
| `instance`, `tag` | `null` | Which instance fronts it: exactly one of the two |
| `entryPoint` | `null` | With `tcp` or `udp`: the declared entry point of the instance it takes, alone. A service with a second port declares a second endpoint |

`opensPorts` stands beside `endpoints`: true when the service opens
its ports for the entry machines itself (§7.3, D218). `byTag` too: on
the tailnet it opens them by the entry machine's tag (§7.3, D315).

An endpoint with one name on several machines is one backend with
several servers. Two names on one hostname and path are an error.

From each endpoint `ingress` writes one file of Traefik's file
provider on every entry machine of the instance: a router per
hostname, a service with one server per backend machine, the health
check. An exact hostname wins over a wildcard, then the longest path:
the priority is written, because Traefik's own is the length of the
rule. With `protocol = "https"` the backend's certificate is checked
for the first hostname, against the machine's trusted issuers. Round 2: a static
web server on another machine, on its private address, declared with
these fields, answered 200 through the instance.

### 7.2 The reachability rule

Each backend is reached over one network (D223). One instance may use
several. Both sides read the rule from `services/ingress/networks.nix`,
so the address that is dialled and the port that is opened are of one
network.

A network is one instance: a shared LAN (`node_transport`; no service of
this repo writes it since D300) or a VPN (`private_network`: the interface, the
addresses, or a name when the VPN gives addresses at run time). A
Headscale client exports its tailnet there.

| The backend is | Traefik dials | Who may reach the port |
| --- | --- | --- |
| on the entry machine itself | loopback | loopback only |
| on one LAN with the entry machine | its address there | the entry machines, by address, on the LAN's link |
| in one VPN with it, and no LAN | its address there, or its name | the same, on the VPN's interface; on the clan's tailnet by the entry machine's tag (§7.3); by the interface alone in another VPN whose addresses are known at run time only |

- `network` names another one than the default.
- An evaluation error: no shared network; several of the kind that
  decides (two VPNs and no LAN), until `network` names one; a named
  network that one of the two is not in.
- `address` still says where to dial. The port then opens for every
  known address of the entry machines, on any link, unless `network`
  is set too.
- What goes to a backend leaves by its network's interface only. With
  a VPN down its private address would follow the default route, in
  plain HTTP: the entry machine drops it instead (`ingress-networks`,
  IW05). Not with a name.
- A backend on the entry machine itself needs none of these exports:
  loopback. So one machine, `ingress` and one app service are a whole
  setup, with no other network and no cluster (D208).
- Between an entry machine and a backend on another machine the hop
  is plain HTTP on that network unless the backend serves TLS
  (`protocol = "https"`). On the tailnet WireGuard encrypts it; on a LAN
  nothing does. Stated, not solved.

### 7.3 Who opens the port

- A clan service that exports an endpoint opens its port itself and
  says so with `opensPorts` (D218). Its machine needs no role in the
  instance. `services/ingress/consumer.nix` gives it the rules, and the
  entry machines' addresses for its list of trusted proxies.
- The role `backend` does it for the rest: endpoints it declares
  itself (`endpoints`), and a service that does not set `opensPorts`.
  Without the role such an endpoint on another machine is an
  evaluation error of the entry machines: its port would stay closed.
- Either way the port opens for the entry machines only, and every
  other sender is dropped **before** any port mapping. Docker forwards
  a published port past the firewall's input rules, so a rule there
  would leave a container open to the whole network.
- So nobody else reaches such a port, a metrics scraper neither: what
  others must reach gets a port of its own.
- The role's `sources` adds addresses the entry machines come from.
- **On the clan's tailnet** nobody knows an address before the machines
  run, so the two sides know each other by tag (D315):
  - the entry machine carries `tag:ingress-entry-<instance>`, the backend
    `tag:ingress-backend-<machine>`, and the policy grants the one the
    other's ports;
  - the policy is not enough: it lets a person's own device reach every
    machine. So the backend asks for the addresses of the entry's tag
    (`lib/tailnet-peers`) and drops every other sender on `tailscale0`;
  - until the first answer the set is empty and the port is closed. The
    last answer stays through restarts and a reboot, and a reload of the
    firewall fills the set again.
  - The role `backend` does this. A service that opens its own port does it
    with `consumer.nix` (`tagged`) and says so with `byTag`, as `odoo`
    does. `headscale` cannot: it serves the tailnet it would ask. `mdmesh`
    needs the entry's address in its configuration, so it does not run
    behind an entry that is known by tag only.
  - An entry machine gets its tag only when it dials such a backend. A
    machine with a tag is no person's any more: a device of a person still
    reaches it, and it reaches what is granted only. On a machine already
    in the tailnet the operator sets its tags once:
    `headscale nodes tags set <node> <all its tags> --force`, on the server.

### 7.4 Systemd and Docker, same host and another host

| Backend | Same machine as Traefik | Another machine |
| --- | --- | --- |
| A systemd service | The export; loopback | The export; the site's link |
| A container a clan service declares (`oci-containers`) | The export; the published port on loopback | The export; the published port, opened by the service or the role `backend` |
| A container nobody declared | Traefik's Docker provider, off by default, by label, this machine only | Not offered |

- The Docker provider needs the Docker socket. Upstream warns that
  this is access to the host (§13). So it is off by default, and
  Traefik reads a socket proxy that only lists containers, never the
  socket itself (D201, Q14) *(planned; to prove: `ingress-docker`)*.
- Docker and the guards on one machine: `specs/host-services.md` §7.2.

### 7.5 Headscale, the first consumer

| Part | Today (`specs/headscale.md`) | Behind `ingress` |
| --- | --- | --- |
| TLS | Headscale itself, or the machine's nginx (D128) | A third mode, `tls.mode = "ingress"`: Headscale on plain HTTP on loopback or the site link, and the export |
| The certificate | Headscale's ACME, or nginx's | The instance's (§6.4): `acme` by `http`, no DNS token |
| The client's address | Seen directly, or from loopback's header | From the entry machines' header only |
| The DERP relay (HTTPS, an upgrade) | Served by Headscale | Through Traefik (suite `headscale-ingress`, HI03) |
| STUN (UDP 3478) | Served by Headscale | **Not through a proxy** (below) |
| The per-source limit (D124) | nftables on the Headscale machine | CrowdSec and the instance's own limits on the entry machine; the old table would count the entry machine as one source |

- STUN tells a client the address the server sees it from. Behind a
  UDP proxy the server sees the entry machine. The
  answer is then wrong for every client and NAT traversal breaks
  without an error. STUN cannot be fronted.
- Decided (D196, Q7): of Headscale, HTTPS only goes through
  `ingress`. The STUN port stays on a public address of the Headscale
  machine itself. The relay map has a node of its own for it, for STUN
  only, with that address (HI04: the client learns its own address).
- The control protocol upgrades a request and stays open, quiet for up
  to an hour. Traefik's read timeout leaves such a connection alone: it
  counts until a request has arrived (HI05: 25 s of quiet with a
  timeout of 5 s; an unfinished request is cut at 5 s).
- The metrics stack (`specs/host-services.md` §9) comes later: Grafana
  behind a hostname, Prometheus and Alertmanager only if the owner
  asks. The `monitoring` service declares the export.

### 7.6 MDMesh, the second consumer

MDMesh is an Android device manager made of containers. **Built**: the
clan service `mdmesh` (`specs/mdmesh.md`, D212, VM suite `mdmesh`). It
replaces the NixOS module in external-systems/modules, which no machine
ran, and keeps its scope: for tests and demos, with no backup of its
data.

| What it needs | Today, behind nginx | Behind `ingress` |
| --- | --- | --- |
| The site | a proxy to the published loopback port | an endpoint with `path = "/"` |
| Files it serves beside the app (`/apks/`) | nginx serves a directory | a small static server of the service's own on loopback, and a second endpoint with `path = "/apks/"`: Traefik serves no files |
| Uploads of up to 500 MB | a body limit of 600 MB, no buffering | `readTimeout` on the endpoint. Shown: a slow upload of 71 s arrives (`mdmesh`, MD09) |
| A socket that is idle up to an hour | read and send timeouts of an hour | as Headscale's (§7.5). Shown for a socket quiet over a minute (`mdmesh`, MD10); an hour is not tested |
| The client's address | it trusts its own host only | the entry machines' addresses when they are other machines |

Odoo is the third: the clan service `odoo` (`specs/odoo.md`, D316), with
its websocket as a second endpoint on `/websocket`.

### 7.7 Middlewares

A middleware changes or refuses a request before the backend sees it:
headers, a redirect, a login, a limit. Traefik has one kind of
middleware and several places to define it. The rule (D213):

| The middleware is | Defined in | Used by |
| --- | --- | --- |
| shared, or for a systemd or container site | Nix, on the instance (`middlewares.<name>`), written to the file provider | An endpoint by name (`middlewares = ["<name>"]`), and routes of the cluster as `<name>@file` |
| one app's own, in the cluster | A `Middleware` object in the app's namespace (GitOps) | That namespace's routes only |

- **A host site never depends on a cluster object.** Traefik would
  accept `<namespace>-<name>@kubernetescrd` on a host site's router.
  The service refuses such a name in an evaluation error: the site
  would break when somebody deletes the object, or when Traefik starts
  while the cluster is away.
- A name an endpoint asks for and its instance does not define is an
  evaluation error, not a router that fails at run time.
- An `IngressRoute` names a shared one directly. An `HTTPRoute` can
  only name a `Middleware` object of its own namespace (`ExtensionRef`,
  which needs the CRD provider): there, a small `chain` object that
  lists `<name>@file` (`ingress-entry`, IE20 and IE21).
- A route may name a *service* of another provider too, and Traefik's
  default lets every namespace do it: `api@internal` answers without
  the dashboard's login, `backend-<name>@file` is the entry machine's
  own. The Gateway provider gets an empty `crossProviderNamespaces`,
  which allows none (`ingress-entry`, IE18 and IE19: open without it).
- `crossProviderNamespaces` of the CRD provider is the instance's
  namespaces, so each may name an `@file` middleware. A
  shared middleware can hold a login's hashes, but naming it gives a
  namespace its effect, not its content.
- A secret in a middleware (a password file, a client certificate) is
  a file: `middlewareSecrets = ["admins"]` makes a prompted clan var
  and the credential `/run/credentials/ingress-<instance>.service/admins`,
  which the middleware names (`basicAuth.usersFile`). Never a value in
  Nix: the store is readable by everybody.

### 7.8 Logins and the dashboard

A login is a password middleware the service makes whole (D214):
`logins.admin = {}` is the middleware `admin`, and an endpoint takes it
with `middlewares = ["admin"]`.

| Part | Where it is |
| --- | --- |
| The password | A clan var with `deploy = false`: generated (six words), or typed with `prompt = true`. It never reaches a machine; the operator reads it with `clan vars get` |
| Its bcrypt hash | A clan var, a credential of the instance's unit |
| The request to the backend | Without the password (`removeHeader`) |

The dashboard is off by default. Traefik's documentation advises
against it in production, because it shows the whole configuration. So:

- `api.insecure` stays off: there is no dashboard port. One router
  leads to the API, on `dashboard.hostname`, over HTTPS only.
- A request passes `dashboard.sources` (when set), a rate limit, then
  the login. The limit is there because every try costs a bcrypt.
- Recommended: set `sources` to a private network or the tailnet. A
  password alone on the open internet is the weaker choice.
- It is read-only. It shows routers, services, hostnames, backend
  addresses and middlewares, and with a cluster every route the
  instance reads.

## 8. Layer 4

Jool and kube-proxy are gone (D207). Layer 4 goes through Traefik, or
past the entry machine (§10.4).

| The service | Path |
| --- | --- |
| Normal TCP or UDP | an entry point of an instance |
| Heavy, or needs the client's address on a protocol without the PROXY protocol | the bypass path |

### 8.1 One port number, many addresses

Traefik has no rule on the destination address, and one entry point
without TLS leads to one backend. nftables knows the address. So each
public address and port gets an entry point with a port of its own,
and nftables redirects to it, as it does for HTTP (§5.2):

| Public | Traefik's own port | Backend |
| --- | --- | --- |
| `[2001:db8:0:1::a]:5432` | 15001 | database A |
| `[2001:db8:0:1::b]:5432` | 15002 | database B |

- One instance is enough. One /64 holds as many addresses as anyone
  needs. On IPv4 each needs a paid address, or another port.
- Shown for HTTP on two instances (§12.3). For TCP and UDP listeners of
  ONE instance: four listeners on one port number, TCP and UDP on two
  addresses of each family, each answered from the address the client
  asked (`ingress-l4`, IL01 and IL02).
- TCP with TLS needs none of this: many names share one address and
  port by SNI.

### 8.2 Balancing

- Traefik balances over every server of the service: pods on any node
  by pod address, or the machines that export one endpoint. TCP: one
  choice per connection. UDP: one per session.
- In a cluster: TCPRoute or IngressRouteTCP for TCP; IngressRouteUDP
  for UDP, because Traefik supports no UDPRoute (§13).
- The backend sees the entry machine as the sender. A TCP backend that
  speaks the PROXY protocol may be told the client's address
  (`proxyProtocol`, version 1 or 2; IL06). It must believe the entry
  machines only: a header the client sends itself is payload (IL08).
- TCP with more than one server: Traefik connects to each every 2 s,
  and a dead one gets nothing. Without the check it got half of the
  connections, and they failed (IL12). Traefik has no check for UDP.
- A UDP session ends after a time of silence: 30 s here (`idle`), 3 s
  in Traefik. A server that answers later is not heard (IL03, IL04).
  The read limit of HTTP does not cut a quiet TCP connection (IL05).

### 8.3 When a second instance

An entry point is static: a new one restarts the instance's Traefik,
about 3 s dark (§12.5). A separate instance for layer 4 keeps that
away from the websites. It is a choice, not a rule: its cost is one
more process, and with a cluster one more token.

What is lost against Jool: a new layer-4 Service no longer gets a
public IPv6 address without a deploy.

## 9. CrowdSec

Built in, on by default (D187). Per machine: one engine and one
firewall bouncer, shared by every instance on it. Per set of entry
machines: one Local API, on one machine (D195, Q6).

**Built** (step 6; nix-unit `ingress`, VM suite `ingress-crowdsec`),
also for a CDN instance (step 10; `ingress-cdn`, below).

| Part | Rule |
| --- | --- |
| Detection | The engine reads every instance's access log, also after a rotation. Its rules: the hub's Traefik collection, `crowdsecurity/syslog-logs` and `crowdsecurity/dateparse-enrich` |
| The rules' source | `crowdsec-rules` of external-systems/pkgs, pinned with the lists they read. No rule is fetched at run time. nixpkgs' module downloads them at every start, so it is not used |
| Remediation | The nftables bouncer in set-only mode: it fills two sets, the service owns the table, the chains and the rules. A ban lasts four hours |
| Where | Prerouting, ahead of Traefik and of every forwarded packet. sshd's ports are exempt unless `crowdsec.ssh.enable` (§9.2): a ban does not lock the deploy path. Tailscale's UDP port and `crowdsec.exemptPorts` are exempt (D286). `crowdsec.never` and the entry machines' own addresses are exempt too |
| IPv6 | A client is its /64: counted, banned and matched as that. The firewall bouncer cuts the length off a range and bans the first address only, so the engine names the network's first address and the table matches by /64 |
| By hostname | `crowdsec.neverFor.<hostname>`: the engine drops those lines before it counts (IC17). The ban has no hostname: a scan of another site bans the address on every site (IC18) |
| Location | `crowdsec.location.enable`: DB-IP's City and ASN Lite databases from nixpkgs, under the file names the engine opens (IC19, IC20) |
| Community blocklist | `crowdsec.community.enable` (D262): the machine of the Local API fetches it from CrowdSec's Central API every two hours, and every bouncer gets it like any ban. Sent there: the registration (a random name), the names of the rules, and the engine's own metrics, with the names of the machines and bouncers. That earns the "Lite" list, at most 3000 addresses. The engine (1.8.2) does not start when its login there fails: the unit tries the login first and starts without it, and a timer joins later (IC21, IC22, IC24, IC26) |
| Reports | `crowdsec.community.share` (D263). CrowdSec counts reports of unmodified hub rules only, by their hash. So the scenarios are installed as hub items, with their entries of the hub's index at the same pin; the build fails on one that is no published version. Custom rules, bans by hand and the context of a request are never sent (IC23, IC25) |
| Sharing | One Local API (`crowdsec.localApi`), on any machine with a role in the instance. Every entry machine's engine sends its alerts there, and every bouncer reads its decisions from there. No second Local API |

- The parser `syslog-logs` is needed because its second half names the
  program of a line that is not syslog, and `traefik-logs` takes lines
  of the program `traefik` only (read in both rules, 2026-12-25; the
  field test saw 0 of 21 lines parsed without it).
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
- A firewall reload does not touch the bans. The table is not one of
  NixOS' `networking.nftables.tables`, which a reload makes anew: a unit
  of its own loads it and keeps its sets (`ingress-crowdsec`, IC10: not
  missing once in some 800 looks through a reload and a restart of the
  firewall). In the field test the table was NixOS', and a ban was gone
  for about 0.5 s. What still opens a gap: the bouncer empties its sets
  when it stops, so a deploy that restarts it leaves bans out until it
  has fetched them, a few seconds.
- While the Local API's machine is away, every bouncer keeps the bans
  it has and learns no new one. Accepted (D195), shown (IC13). An alert
  raised meanwhile is sent when it is back (IC14). A bouncer that
  starts while it is away has no bans until then (IC16).
- A ban for an IPv4 range bans its first address only (the bouncer, as
  above). Left, stated.
- The Local API takes one listen address (round 2): with clients
  elsewhere it listens on every address, and the firewall admits those
  machines only (IC09). It speaks plain HTTP: the site's link is private.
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
- The plugin ran on two machines (§12.5): a ban for the client a
  trusted proxy names acted within 3 and 10 s and touched nobody else.
- By default it fails closed when the Local API is away
  (`updateMaxFailure`): every request is refused. It ran with `-1`:
  the ban held and the sites stayed up. Recommended; the owner has not
  confirmed it (§14.2).
- The firewall bouncer still runs on the machine: its sets hold the
  other instances' clients.

**Built** (`ingress-cdn`, IX01 to IX17; nginx as the CDN):

- The client is the last address of `X-Forwarded-For`, the one the CDN
  appended: for the log, the ban, `limits.rate` and `dashboard.sources`
  (IX08, IX12, IX13). What the client wrote in front of it changes
  nothing. One proxy in a row: with two, the client would be the first
  proxy.
- A CDN passes on the forwarded headers it does not set itself
  (`X-Forwarded-Host`, `X-Real-Ip`, ...), and Traefik would believe
  them. They are dropped, all but `-For`, `-Proto` and Traefik's own
  `-Server` (IX02).
- Every instance deletes headers with other signs than letters, digits
  and dashes (`aliasHeadersStrategy`): to many backends
  `X_Forwarded_For` is `X-Forwarded-For`.
- The plugin is at the entry point: every HTTPS site has it, the
  cluster's too. Not TLS passthrough, layer 4 or the redirect of port
  80.
- Each Traefik with the plugin has a key of its own: a bouncer's key
  holds its place in the stream of decisions.
- The plugin compares single addresses. pkgs patches it: a ban of an
  IPv6 /64 is for all of it (IX11).
- `trustedProxies` are never banned (IX09).

### 9.1 A proxy in a cluster (D249, D253)

A cluster whose proxy is a pod (Envoy Gateway) has no entry machine and
no log file. Two roles, of one instance:

| Role | Where | What runs |
| --- | --- | --- |
| `reader` | one machine outside the cluster, in its tailnet | the engine and, unless `localApi` names another machine, the Local API. It follows the logs of the pods named by namespace and label, through the Kubernetes API |
| `bouncer` | every server of the cluster | the firewall bouncer and its table. No engine |

- **The way to the API:** the reader exports `ingress_logs` (its cluster
  and namespaces). The kube service opens the API port to the reader's
  address, adds a token line for the user `clan-logs-<instance>`, and
  binds it to pods and their logs in those namespaces. Nothing else: no
  Secret, no other namespace (IY08, IY09). The API servers are behind a
  HAProxy on loopback, as for an entry machine (§6.3).
- **The parser:** `clan/envoy-logs` reads the JSON that Envoy Gateway
  writes by default. The client is `downstream_remote_address`, never
  `x-forwarded-for`, which the client may write itself (IY06).
- **A bouncer machine has a key and no login:** it reads decisions and
  can raise none (IY11). A server that is broken into bans nobody.
- **What a namespace is worth:** whoever may run a pod with the right
  labels there can write log lines, so can have anybody banned. The
  namespace must be the proxy's own.
- **Lost lines:** the logs are followed, never read back. What a proxy
  writes while the API is away is not judged (IY14 shows that reading
  goes on by itself).
- **On the tailnet (D294):** a cluster has no addresses at build time, so
  each side finds the other by tag.

  | Tag | Carried by | Reaches or is reached |
  | --- | --- | --- |
  | `tag:ingress-logs-<instance>` | the reader | reaches the API port of the cluster's servers |
  | `tag:crowdsec-user-<machine>` | every engine and bouncer that dials the Local API of `<machine>` | reaches TCP 17990 there |
  | `tag:crowdsec-api-<machine>` | the machine of the Local API | is reached there |

  The answers are kept on disk, so a reboot needs no Headscale. The
  Local API's machine checks a second time: a table of its own drops
  17990 from every tailnet machine without the tag. The policy lets the
  owner's untagged machines reach everything, and an engine's API is
  nothing they need. The table's set is empty until the first answer:
  closed, never open. `crowdsec.never` holds the tailnet's ranges by
  itself.
- **Needs a public link that is no Cilium device.** The bans are in
  nftables' prerouting. On a link Cilium owns, a packet for a load
  balancer address is redirected before it. On an entry (`edge`) the
  public link is not Cilium's: on real servers a rule at the bans' place
  stopped every request to Envoy, and only while it was there (6 of 6
  answered before, 0 of 6 with it, 6 of 6 after; 2026-12-27).
- Behind a CDN the packet's source is the CDN, and these bans do
  nothing: D250.

### 9.2 SSH (D285, D286)

`crowdsec.ssh.enable`, off by default, on an entry machine:

| Part | Rule |
| --- | --- |
| Detection | The engine follows the journal of the machine's sshd, as one service (IC27) or started by its socket (`startWhenNeeded`, HF09), with the hub's collection `crowdsecurity/sshd` at the same pin. Nothing is fetched. Another sshd on the machine (a remote builder's) is a unit of its own and is not read (HF12) |
| The ban | One set of bans for everything: who scans a site loses SSH, who guesses logins loses the sites (HF08, HF09). Four hours. Open connections from the address stop too |
| Who is spared | `crowdsec.never`, on every port (HF10) |
| A login that succeeds | Never counts. At sshd's level VERBOSE each key a client offers before the right one is a line "Failed publickey": a rule of ours drops these lines (HF13). At the level INFO sshd does not write them |
| What counts | A user that does not exist, a wrong password, a connection closed before a login, more keys than `MaxAuthTries` allows. The sixth in quick succession is a ban |
| Off | A ban leaves sshd's ports open, as before |

- **The way to lock yourself out:** your address changes, so it is no
  longer in `never`, and then logins from it fail six times (a wrong
  user, an agent with more keys than `MaxAuthTries`). A new address by
  itself is no ban, and logins that work never make one. Ways back in:
  - the tailnet: its addresses belong into `never`, and its port is open
    to a banned address (HF14);
  - any other address;
  - four hours of waiting;
  - the provider's console: `ingress-cscli decisions delete --ip <address>`.
- **Ports a ban leaves open:** Tailscale's own UDP port, always, and
  `crowdsec.exemptPorts`. WireGuard drops what a stranger sends. Without
  it a ban of a home's or an office's address would cut the direct paths
  of every tailnet machine there. A machine with no direct path uses the
  relay: where that is behind this instance (Headscale's own), a ban cuts
  it, and Headscale too.
- **CrowdSec away:** no unit depends on it. Killed or stopped, SSH and
  the sites stay open to everybody (HF15).
- It reads one machine's sshd. Entry machines that share a Local API
  share these bans too, and each closes its own sshd by its own option.

### 9.3 A failed login that looks like a page (D315)

**Built** (nix-unit; suite `odoo`, OD16 to OD18).

- The hub's brute-force rules count 401 and 403. Many applications answer
  a wrong password at their form with 200 and the same page.
- An endpoint names it with `failedLogin`. Each of its hostnames becomes
  one scenario, `clan/failed-login-<hostname>`: a POST to a path that
  contains `path`, decoded, with `status`. More than ten in a row, and then
  more than two a minute, is a ban like any other.
- Every user of one office behind one IPv4 address counts as one client:
  `crowdsec.neverFor.<hostname>` is the way out.
- These are rules of our own: never reported to CrowdSec (D263).

## 10. What it reads, exports and asks of others

### 10.1 Exports

| Export | Scope | Fields |
| --- | --- | --- |
| `ingress` (new, version 1) | entry machine in instance | `instance`, `cluster`, `scope`, `tags`, `addresses` (as declared), `private` (the machine's addresses on the private link, for backends' firewalls and trusted proxies), `hostnames`, `dns` (zones, names, the proxied flag and the targets, §5.4), `gatewayClass`, `ingressClass`, `gateway` (what §6.5 renders), `floating` (what moves as one unit, §5.3), `health` (each instance's endpoint, for the mover), `metrics` (the scrape target) |
| `ingress_backend` (new, version 1) | a machine, declared by any service | §7.1 |
| `ingress_logs` (version 1) | a `reader` in instance | §9.1: `instance`, `cluster`, `namespaces` |

With a `cluster`, `ingress` reads `kube_cluster` (name, members and which are servers,
`apiPort`),
`node_transport` (its own and the backends' addresses on a LAN),
`netif` (links and addresses), `ingress_backend`, `floating_ip`.
Each is optional: a missing one is an error only where a setting needs
it (D208).
As `edge` does, by export, never by another service's role names
(D58).

No secret is in an export.

### 10.2 What the kube services add

Read from the `ingress` export of the instances that name the
cluster, as the `floating_ip` export is read today
(`specs/floating-ip.md` §9, "the cluster's side"):

| Addition | Detail |
| --- | --- |
| The identity | One line per instance in the API servers' static token file, from the shared var (§6.3, D192). One more for an entry machine that is no node and is a `floating-ip` candidate: allowed the lock object only (D197, Q9). |
| RBAC | The roles and bindings of §6.2, in the bundle. The named namespaces exist and carry the label |
| CRDs | Gateway API (standard channel) and Traefik's, pinned artifacts of external-systems/pkgs, in the bundle. Only when an `ingress` instance names the cluster; a cluster without one stays as it is (D199, Q12) |
| The GatewayClass and the Gateway | One of each per instance, in the bundle; the Gateway unless `gateway.enable` is false (§6.5). Routes are never rendered |
| Two kinds of Secret | Only when asked (§6.5) |
| A firewall row | The API port on the servers for the entry machines that are no member and for the `reader` machines (§9.1), by address (`specs/kube.md` §11.1) |
| The pod gate | A pod admits an instance's entry machines when it, or its namespace, is labelled `clan.lol/ingress-<instance>=allow`, never by `clan.lol/outside=allow` (D193, Q4). Today a machine that is no node is `world`, and `clan.lol/outside=allow` would open the pod to everyone. **Built**: one deny per entry machine, whose pods are those without a label of any instance on it; the rule for everybody outside leaves the machine out (`ingress-entry`, IE06 and IE07). A machine with several IPv6 addresses sends from any of them, so the gate knows all of netif's and of its instances' (`ingress-clusters`, IK16) |
| Admission | A Gateway or an IngressRoute of an instance's class only in the instance's namespaces. A Gateway of an instance with `clientAuth.mode = "require"` only with `spec.tls.frontend` (D198, Q10) |

This changes `SPEC.md` §3.2 and §5 for a host proxy and its CRDs
(D182). Cilium stays networking only (D1): its Gateway API and
ingress controller stay off.

### 10.3 Other services

| Service | Change |
| --- | --- |
| `lib/guards` | The entry tables are guard tables: `sources`, the bouncer's chains, the redirect. `ingress` forwards nothing and sets no forwarding sysctl |
| `mdmesh` (new) | §7.6 |
| `headscale`, `monitoring` | The export, and a mode without their own TLS (§7.5). `monitoring` scrapes each instance's metrics |
| external-systems/pkgs | The pins: Traefik, CrowdSec, both bouncers (the firewall one and the Traefik plugin's source), the CRDs, and the CDN's ranges as named sets (D194) |
| `edge` | None |

### 10.4 The bypass path

Gone with the kind `local` of `edge` (D191, D300). A Service that needs the
client's address takes a public pool: the entry keeps the address, and a pod
on the entry itself is served with no tunnel.

### 10.5 Packet paths

HTTP through Traefik:

1. The client's packet arrives on an entry machine's public link.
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

## 11. Security model and the known holes

What an entry machine is: the one machine that the internet
talks to on purpose. It holds one read token per instance, the
private keys of host backends' certificates, and CrowdSec's
credentials. It holds no kubeconfig that writes, no CA key, no
provider token unless it is a `floating-ip` candidate.

| # | Hole | Closed, or left |
| --- | --- | --- |
| 1 | Was: the Jool pool's single route | Gone with Jool (D207) |
| 2 | All ingress and its replies pass one machine's network limit | Left, stated: Traefik layer 4 ran at 2.4 to 2.5 Gbit/s through the 2-vCPU machine, 35 % CPU; the server type's network was the limit (field test). Ways out: a larger entry machine, an entry machine that is a node |
| 3 | The token on an internet-facing machine | Narrowed: one token per instance, read-only but status; Secrets in named namespaces only; rotation by a var (§6.3). A thief of a `namespaces` token reads those namespaces' Secrets, Services and routes. A thief of a `cluster` token reads every Service, EndpointSlice, ConfigMap and route of the cluster, and Secrets in the instance's named namespaces only (D193). He reaches every pod the entry machine reaches, with or without the token. Round 2 measured the three tokens' reach (§6.2). An IngressRoute may name a Service in another namespace only when `allowCrossNamespace` is on: it stays off |
| 4 | No detection for layer 4: CrowdSec reads HTTP logs only | Left: bans made elsewhere act there (the sets are ahead of everything). Planned: per-source rate limits in nftables on layer-4 entry points, as `headscale` has (D124) *(not verified)* |
| 5 | Traefik connections drop when the addresses move | Left, stated. HTTP clients retry; long-lived TCP and UDP sessions break once per move. Planned moves are drained first (`floating-ip`, R15d). |
| 6 | The bouncer's sets are empty after a firewall reload | Closed for a reload: the bans' table is loaded by a unit of its own (§9). When the bouncer itself restarts, the gap of a few seconds fails **open** for bans only. Failing closed would drop every site at every deploy. `sources` and the guards never fail open: they are static rules under the verifier |
| 7 | Traefik is on the path of everything of its instance: one bad dynamic object or file can break all its sites | Narrowed by instances: a tenant's instance breaks the tenant only. Files are checked at build time. Traefik keeps its last valid configuration when a provider hands it a bad one *(not verified)*. A cluster-scoped instance stays one blast radius: who may write a Gateway of its class is admission's, by namespace (D198) |
| 8 | IPv4 scarcity: two instances cannot share a port on one IPv4 address | Left, stated: an IPv4 address per instance that needs 443 on IPv4, or the instance is IPv6-only (behind a CDN that speaks IPv4 to clients: §3.1), or the sites share one instance |
| 9 | An entry machine that is also a cluster node: its public link is a Cilium device there, and Cilium answers LoadBalancer addresses and NodePorts ahead of any socket and of nftables | Closed by a rule: an address of an instance is in no LB-IPAM pool of the cluster (an evaluation error), and NodePort Services and pod host ports are refused already (`specs/kube.md` §11.3). Shown on a k3s server without `edge` (`ingress-standby`, IS07, IS08, IS13). The pod gate does not hold there: a node reaches every pod, with or without an instance. Not tested: `edge` on the same uplink |
| 10 | STUN and every protocol that reports the client's address break behind a proxy (§7.5) | Closed by a rule: such a port is not fronted; it stays on the backend's own address |
| 11 | A banned client behind a CDN cannot be dropped in nftables (§9) | Closed by a rule (D194): the ban acts in Traefik, through the pinned plugin. Left: the banned client's requests still reach Traefik and cost a TLS session each *(to prove: `ingress-crowdsec`)* |
| 12 | Mutual TLS of a Gateway is the Gateway author's to ask for (§6.4) | Narrowed twice: `sources` in nftables always holds, and the rendered Gateway always has it (§6.5), and admission refuses another one without it (D198). Round 2 showed both locks by hand, without admission (§12.3) *(to prove: `ingress-mtls`)* |
| 13 | A CDN's ranges and its shared client certificate prove "from the CDN", not "from my zone": another customer of the CDN can reach the origin through it | Closed by the zone's own client certificate, which tells the account apart (§3.1, D205) *(to prove: a field check with the real CDN)* |
| 14 | A pinned list of the CDN's ranges goes stale | Left, stated: a new range is refused until the pin is bumped and deployed. It fails closed. The CDN lists a range before it uses it (§13) |
| 15 | An ACME client's DNS token on an internet-facing machine | Narrowed: none unless §6.4 needs one; then for one zone, for one unit. A thief can write records and get certificates for that zone |
| 16 | One long `readTimeout` widens slow requests for every site of the instance | Left, the operator's choice: an evaluation error asks for it (§7.1); an instance of its own avoids it |

Also true, and not a hole of this design: the hop from Traefik to a
pod is plain HTTP on the provider's private network unless the pod
serves TLS.

### 11.1 The host's own firewall (D228)

On every entry machine, in a table ahead of NixOS's own:

- mDNS (UDP 5353) from outside is dropped, whatever opened it. Outside
  is every sender that is not on a private network.
- `hostFirewall.sshSources`: SSH from these and from private networks
  only. Null leaves SSH to the machine's own firewall.
- 80 and 443 are open at the instance's `addresses` only (§5.2).
- `limits.connections` (off): new connections per client and second to
  the instance's public ports. An IPv6 client is its /64;
  `trustedProxies` are not counted.

A provider's firewall in front stays worth having: it also holds while
the machine boots.

## 12. Comparison and evidence

### 12.1 The ways in (the field test, before the tailnet)

| Way | Who serves | The client's address | Protocols | Speed in | When a node dies |
| --- | --- | --- | --- | --- | --- |
| `ingress`, Traefik | every node's pods, by pod address | a header (HTTP); lost on layer 4 | HTTP 1.1, 2, 3, gRPC, TLS, declared TCP and UDP ports | 2.4 to 2.5 Gbit/s through the 2-vCPU machine | not measured (with all nodes up: 15 of 15, spread 5/5/5) |
| `edge`, kind `ecmp` | every node with a ready pod | kept | any | about 1 Gbit/s to other nodes (the tunnel) | 0 of 270 failed on a pod's loss |
| `edge`, kind `local` (gone, D300) | the holder's own pods | kept | any | 6.9 and 9.8 Gbit/s | the address moves (`floating-ip`) |
| A floating IPv4 in a Cilium pool, `Cluster` | all nodes | lost on other nodes | any | not measured | not measured |
| Cilium DSR | | | | | other nodes never answered |
| The provider's load balancer | all nodes | lost without the PROXY protocol | TCP only, IPv4 and IPv6 | not measured | the provider's health check |

Inside the cluster, for scale: pod to pod TCP 5.9 to 6.5 Gbit/s with
one flow and 9.2 to 10.6 with 16; UDP at 100 Mbit/s without loss.

### 12.2 `ingress` and `edge`

| | `ingress` | `edge` (`ecmp`) |
| --- | --- | --- |
| Layer | 7, and 4 through a proxy | 3 |
| Needs between entry and backends | a routed network | a tunnel per entry and node, BGP, BFD |
| FRR | none | on entries and nodes |
| The client's address | a header | the packet's own |
| A new HTTP site | an object in the cluster, no deploy | a Service; the proxy is day-2 |
| A new layer-4 port | a deploy | none |
| State on the entry machine | connections | none (`notrack`) |
| A filter by behaviour | CrowdSec | none |
| The best home | services outside a cluster | a cluster's public Services |

Both in one clan: the cluster's entries run `edge`, and a machine that is
no node runs `ingress`. `edge` carries the cluster's traffic (D239) and `ingress`
what is outside the cluster.

- Each has floating addresses of its own. `ingress`: in no LB-IPAM
  pool. `edge`: the cluster's public pool. For IPv6 that is two
  floating /64: a provider routes one to one machine.
- HTTP goes to `ingress`; what must keep the client's address, and
  ports that apps open themselves, go to `edge`.

Does `ingress` use FRR or ECMP? No. On this provider a machine
cannot pick a next hop on the private network, so ECMP to backends
needs a tunnel, and a tunnel there runs near 1 Gbit/s (field test: 0.82
to 1.13).

### 12.3 Evidence

Rows about Jool and kube-proxy are kept as the record of what D207
dropped. "Round 2" in the second column: the second round (§12.4). Everything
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
| A ban in Traefik by the plugin | round 2: prepared; later that day: works (§12.5) | none | a real CDN's header |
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
| kube-proxy's `/healthz` says 503 while it programs 47 Services | Explained later (§12.5) |

Design facts found while preparing (read in Traefik's source and
documentation; the run confirmed them where it applies):

- A Gateway listener binds to ONE entry point, chosen by port (§3.2).
- Every instance must list namespace names; a `cluster` instance must
  be able to list Secrets where its Gateways live (§6.2).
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

### 12.5 Round 2, a second session (2026-12-25)

The same machines, by hand, with Traefik 3.8.3.

| Step | Result |
| --- | --- |
| TLS passthrough through a Gateway, exact hostname on the HTTPS listener (D206) | Works on both floating addresses, HTTP/2 and 1.1: the passthrough name gets the pod's own certificate, the HTTPS name the wildcard's |
| The CrowdSec plugin, a ban for the client a trusted proxy names | 403 on one machine after 3 s, on the other after 10 s. Other clients 200. The same header from an untrusted sender 200. Lifted: 200 within 9 s |
| The Local API away for 55 s | The plugin's ban held, the sites stayed up (`updateMaxFailure = -1`) |
| A host backend's health check | Service stopped: 502 for 5 s, then 503. Started: 200 within 1 s. The other sites 200 throughout |
| A deploy that changes Traefik | One site dark for 11.0 s with NixOS' default; 3.1 s with `stopIfChanged = false` |
| Jool on a floating /64, kube-proxy on the machine | 15 of 15 (8/4/3); a ClusterIP, a pod and an unused pool address timed out |
| kube-proxy's `/healthz` 503 | `nodeEligible` is false without a Node object; `/livez` says 200. It was one minor newer than the API server, which Kubernetes does not support |
| Jool and kube-proxy taken off (D207) | Both entry machines and the servers deployed one at a time; every site 200 after it |

### 12.6 Local or through the tunnel (2026-12-27, real servers, by hand)

One cloud site of three servers with 16 cores, one client with 2 cores
in the same location, IPv6, `edge` with the entry on one server. Runs of
4 to 6 s, most of them once: read them as an order of size.

| Path | Result |
| --- | --- |
| Layer 4, the pod on the holder | 7.7 to 7.8 Gbit/s down, 8.1 to 9.3 up (8 connections); 6.2 to 6.4 with one |
| Layer 4, straight to the pod without `edge` (control) | 7.9 down, 8.2 up; 5.5 with one |
| Layer 4, the pod behind the tunnel | 0.80 to 0.86 down, 0.83 to 0.91 up; 0.75 with one |
| Two tunnels at once | 0.78 Gbit/s down together, 1.03 up: one limit, shared |
| Envoy on the holder, four HTTPS downloads | 5.5 Gbit/s |
| Envoy behind the tunnel / spread over all three | 0.79 / 0.86 Gbit/s |
| Envoy, small requests over HTTP/2 | 37 600 per second on the holder, 33 900 behind the tunnel, 44 800 spread; the client was near its own limit |
| Envoy, one request at a time, median | 1.5 ms on the holder, 2.1 behind the tunnel |
| Two servers over the private network, TCP | 5.9 Gbit/s with one connection, 9.5 with 8 |
| The same, UDP with 1350 bytes, no tunnel | at most 1.0 Gbit/s with one flow, 1.3 with 8 |
| From another location over a 1 Gbit/s link | 0.92 on the holder, 0.87 behind the tunnel |

The tunnel is WireGuard, so UDP: the provider's network carries many
small packets badly, and large TCP segments well. One core of the holder
was 93 % busy; spreading the receive work over the cores (RPS) changed
nothing. Not measured: the same with other server types, HTTP/3, and
host Traefik on the same servers.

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
| The static configuration's `Providers` has one field per provider kind (`KubernetesGateway`, `KubernetesCRD`, `KubernetesIngress`), each a single object and no list: one cluster per process. A certificate resolver holds one ACME client | github.com/traefik/traefik, tag v3.8.3, `pkg/config/static/static_config.go` |
| Traefik's ACME client: `tlsChallenge` ("Traefik must be reachable by Let's Encrypt through port 443"), `httpChallenge`, `dnsChallenge` (one DNS provider per process); the store is one file (`acme.storage`) | github.com/traefik/traefik, tag v3.8.3, `docs/content/reference/install-configuration/tls/certificate-resolvers/acme.md` |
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
| 8 | A probe decides whether an entry machine that is no node balances the pool itself; until then `floating-ip` moves the route. Moot since D207 | D197 | §8 |
| 9 | An entry machine that is no node gets a lock identity of its own for `floating-ip`; the lock stays in the cluster. Replaced: such a machine has no lock and no token | D197, D216 | §5.3 |
| 10 | Admission says who may write a Gateway or an IngressRoute of an instance's class, and refuses a Gateway without `spec.tls.frontend` where the instance requires a client certificate | D198 | §10.2 |
| 11 | The first build: k3s, a site of kind `hcloud`, an entry machine that is no node. Since D208 that is the first build WITH a cluster | D199 | §15 |
| 12 | The Gateway API and Traefik CRDs are in the bundle only when an instance names the cluster | D199 | §10.2 |
| 13 | As asked, too wide. Corrected: a certificate per entry machine only for a host backend with `acme`, and only there more than five shards is refused. cert-manager's path has one certificate and no bound | D200 | §6.4 |
| 14 | The Docker provider reads a socket proxy that only lists containers | D201 | §7.4 |

Also settled that day, with no question number:

| Rule | Decision | Where |
| --- | --- | --- |
| One machine serves an instance; the entry `"node"` names no address | D256 (was D202) | §3, §5.1 |
| A CDN instance: forwarded headers believed only from the CDN's ranges; the ranges in the firewall and the client certificate as two locks; the ranges pinned in external-systems/pkgs and changed by a bump, never fetched at run time | D194 | §3.1 |
| Per instance: Prometheus metrics, rate limits and timeouts, a health endpoint the address mover uses | D203 | §6.1 |
| One shared CrowdSec Local API, a bouncer on each entry machine | D195 | §9 |
| DNS: infrastructure records by the infra clan's tofu from the export; application records by external-dns, optional | D204 | §5.4 |

And what the owner settled after round 2, the same day:

| Rule | Decision | Where |
| --- | --- | --- |
| No Jool, no kube-proxy. Layer 4 through Traefik, or a floating IPv4 on the pod's own node | D207 | §8 |
| Whole without Kubernetes; that is built first. One instance per cluster, a known limitation | D208 | §3, §15 |
| Many layer-4 listeners per instance, by address and port; a second instance where restarts matter | D209 | §8 |
| The kube services render the instance's Gateway by default, with an off switch; two Secrets from clan vars on request | D210 | §6.5 |
| A certificate source per hostname; a DNS token only for wildcards and several machines | D211 | §6.4 |
| Paths, timeouts and an address in the backend export; Headscale and MDMesh are its first consumers | D212 | §7 |
| Shared middlewares in Nix, usable from both sides; an app's own in the cluster; a host site never depends on a cluster object | D213 | §7.7 |
| Logins made by the service, the password a clan var that is not deployed; the dashboard on a hostname behind one | D214 | §7.8 |

### 14.2 Open

For the owner:

1. Answered (owner, 2026-12-25): the zone's own client certificate
   (D205).
2. Answered for the owner's infra clan: a DNS stack of its own (§5.4).
   Another clan may choose otherwise.
3. The CrowdSec Traefik plugin while the Local API is away: it
   fails closed by default (`updateMaxFailure`, §9). Recommended: open
   (`-1`). It ran so for 55 s: the ban held, the sites stayed up.

Not known until a probe or a suite says:

4. Settled: a route attaches from a namespace outside those whose
   Secrets a `cluster` instance reads, with the patched Traefik (§6.2,
   D222).
5. What the firewall bouncer does while the shared Local API is away
   (§9). The plugin keeps its bans (§12.5).
6. The whole external-dns chain with an external Traefik (§5.4): read
   in documentation and source, never run.
7. ACME through cert-manager, and the CDN's origin issuer with a
   Gateway (§6.4).
8. Settled: a host backend's router can use a certificate from a
   Secret, and the service does not offer it (§6.4, §6.6).
9. Layer-4 detection: rate limits in nftables and CrowdSec reading
   the firewall's log (hole 4).
10. How fast a CDN stops using a dead origin address, and that it
    reaches an origin with AAAA records only (§3.1).

Not verified in any page read:

11. Was: a TLSRoute in `Passthrough` mode. Tried in round 2 and
    failed: now item 17.
12. That one bad file or object leaves Traefik's last valid
    configuration in place.
13. That the bouncer loads every active decision at its start.
14. Moot since D207 (Jool's port clash).
15. How Headscale's relay map names a STUN address.
16. Settled: why the parser `crowdsecurity/syslog-logs` is needed (§9).

Found by round 2, not solved:

17. Closed: TLS passthrough through a Gateway works with exact
    hostnames (D206, §12.5).
18. Closed: kube-proxy's `/healthz` (§12.5); it is gone (D207).
19. Closed: the CrowdSec Traefik plugin ran (§12.5).
20. Closed: the redirect (§5.2). An instance's ports count from
    `portBase`; the suite `ingress-host` runs two instances on one
    machine, with HTTP/3 (IG14, IG17, IG18).
21. Moot since D207 (Jool per entry machine).

Raised by D208 to D212:

22. Settled: how a cluster's server puts the two Secrets of §6.5 into
    the cluster (IE26 to IE28).
23. What Traefik's ACME client does on an entry machine that does not
    hold the floating address (§6.4).
24. Settled: two clusters share one IPv4 address through a front
    instance (§3.3, D215).
25. Whether Traefik leaves an upgraded connection alone that is quiet
    for an hour (§7.5, §7.6).
26. Settled: none; `floating-ip` needs a cluster (D216).

## 15. Build plan

Each step is one PR: the spec's lines first, then the code, then the
suite. A suite's marker is its name in upper case with `_OK`
(`INGRESS_ENTRY_OK`). Steps 8 to 11 were proven on `site`, which is gone (§0).

| # | Step | Suite | Only a real provider proves |
| --- | --- | --- | --- |
| 1 | external-systems/pkgs: Traefik, the Traefik bouncer plugin's source and the CDN's ranges pinned; the Gateway API and Traefik CRDs as artifacts. CrowdSec and its firewall bouncer are nixpkgs' own. **Done** (pkgs #101) | none (pkgs checks) | |
| 2 | The export interfaces `ingress` (with `dns`) and `ingress_backend`; the address entries `node` and a written address; the evaluation errors of §4.3 for an instance without a cluster. **Built.** An option comes with the step that gives it an effect: `floating:<name>` with step 12, the cluster's with step 8 | nix-unit `ingress` | An infra clan's records made from the export |
| 3 | Role `entry` and role `backend`, one instance, **no Kubernetes**: a systemd service and a declared container, on the entry machine and on another; the redirect; paths; middlewares from Nix (§7.7); logins and the dashboard (§7.8); HTTP/1.1, 2 and 3; certificates from a clan var and by `tls-alpn` and `dns` from an ACME test server; the firewall rows; the health check | `ingress-host` | A public ACME issuer; HTTP/3 through the provider's network |
| 4 | Headscale behind it, `tls.mode = "ingress"`, with its relay and a quiet connection. **Built** | `headscale-ingress` | NAT traversal with the STUN port left on the backend |
| 5 | The clan service `mdmesh`: a slow large upload, the idle socket, `/apks/`. **Built.** Then the module leaves external-systems/modules | `mdmesh` | |
| 6 | Several instances on one machine: addresses, ports, one instance's bad file leaves the other alone; metrics, limits, health per instance. CrowdSec: detection, a ban on every path, the shared Local API over two machines and while it is away, a firewall reload, sshd exempt. **Built.** A ban by the plugin comes with step 10 | `ingress-instances`, `ingress-crowdsec` | |
| 7 | Layer 4: two listeners on one port number, TCP and UDP; SNI; passthrough beside HTTPS; the PROXY protocol. **Built** | `ingress-l4` | |
| 8 | **One cluster** (k3s, a site of kind `hcloud`, an entry machine that is no node): the token, the RBAC, the loopback API front, the rendered Gateway and its off switch, pod addresses, the pod gate, the Ingress and CRD providers, a middleware from Nix on an IngressRoute and an HTTPRoute (§7.7); a thief's reach measured with the token | `ingress-entry` **Built** but for `scope.kind = "cluster"`, a token rotation, several API servers and Gateway listeners for TCP and UDP | The provider's pod routes to a machine that is no node |
| 9 | **Built.** Certificates of the cluster: cert-manager's Secrets by ACME over DNS and from a private CA, both made anew, the annotation, the issuers' Secrets out of the token's reach (`ingress-certs`); the two Secrets from clan vars (`ingress-entry`) | `ingress-certs` | A public ACME issuer with the DNS provider's own solver |
| 10 | **Built.** Mutual TLS and `sources`: a client without the certificate, one from outside `sources`, a Gateway without `spec.tls.frontend` refused; the pinned range sets (`ingress-mtls`). `trustedProxies`, forged headers, bans in Traefik (`ingress-cdn`) | `ingress-mtls`, `ingress-cdn` | The CDN's real certificate and ranges; an IPv6-only origin |
| 11 | **Built.** Several clusters: one instance per cluster on one machine, scopes and classes; two clusters on one IPv4 address through a front instance | `ingress-clusters` | |
| 12 | Two entry machines of one instance. **Dropped** (D256) | none | |
| 13 | An entry machine that is a cluster node (hole 9), as a cold standby. **Built, then dropped** (D256) | none | |
| 14 | The hostile suite: scans of an entry machine's public addresses, the token stolen, a hostile tenant in a scoped instance, a forged sender on the private link | `ingress-hostile` | Whether the provider drops a forged sender on its public network |
| 15 | rke2 twins; the kind `lan` | `rke2-ingress-entry` and on | |

The backends in every suite, for a systemd service, a container and a
pod, are Traefik's `whoami` (which server answered, the headers it got)
and `go-httpbin` (slow, large and odd requests), both from nixpkgs
(owner, 2026-12-25).

The order is the owner's (D208): without Kubernetes first, then
Headscale, MDMesh, CrowdSec and layer 4, and clusters last. D199 still
says what the first build with a cluster is.

Field checks stay by hand until D120's scripts exist: throughput, the
move, ACME, the CDN, external-dns.
