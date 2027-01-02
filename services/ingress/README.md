# ingress

The public front door on entry machines: one Traefik per instance, for
systemd services, containers and a Kubernetes cluster. The
design: `specs/ingress.md` (D182 to D228).

**In development.** Host services work, with no cluster (step 3 of the
build plan, `specs/ingress.md` §15), also several instances on one
machine, CrowdSec, TCP and UDP, and the Gateway API
and IngressRoute objects of one k3s cluster, by namespace or
of the whole cluster. rke2 is a later step.

## Roles

| Role | Machines | What it does |
|---|---|---|
| `entry` | the ones that take public traffic | runs Traefik, redirects the instance's public addresses and ports to it, gets its certificates |
| `backend` | the ones with services no clan service exports | names their endpoints, and opens their ports for the entry machines only, also a container's published port |
| `reader` | one outside a cluster | its CrowdSec reads the access logs of proxies in the cluster |
| `bouncer` | the servers of that cluster | drops who is banned; no engine |

## Example

```nix
inventory.instances.front = {
  module = { name = "ingress"; input = "clanServices"; };
  roles.entry.machines.gate.settings = {
    tags = ["public"];
    acme.email = "admin@example.com";
    middlewares.login.basicAuth.usersFile =
      "/run/credentials/ingress-front.service/admins";
    middlewareSecrets = ["admins"];
  };
  roles.backend.machines.gate.settings.endpoints = {
    # a systemd service on loopback
    site = {
      hostnames = ["www.example.com"];
      port = 8080;
    };
    # a container that publishes 127.0.0.1:8081
    admin = {
      hostnames = ["admin.example.com"];
      port = 8081;
      middlewares = ["login"];
    };
  };
};
```

Traefik is not on the containers' network: a container publishes its
port on loopback, or, on another machine, on its address in the
tailnet.

## One machine per instance

One machine serves an instance. A second one is an evaluation error:
give it an instance of its own. An address that must move when a server
fails belongs to `edge` and `floating-ip`, in front of a proxy in the
cluster.

## The host's firewall

- mDNS from outside is dropped on every entry machine.
- `hostFirewall.sshSources` closes SSH to everybody but these and
  private networks. A wrong list locks you out.
- `limits.connections` limits new connections per client. Off by
  default: many people can share one IPv4 address.

## New domains from GitOps

With `scope.kind = "cluster"` the cluster's side adds domains,
namespaces and routes with no deploy:

```nix
roles.entry.machines.gate.settings = {
  cluster = "prod";
  scope = {
    kind = "cluster";
    namespaces = ["certs"]; # the only ones whose Secrets are read
  };
};
```

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: shop
  labels: {clan.lol/ingress-front: allow} # joins the instance `front`
---
apiVersion: gateway.networking.k8s.io/v1
kind: ListenerSet
metadata: {name: shop, namespace: certs}
spec:
  parentRef: {name: ingress-front, namespace: certs}
  listeners:
    - name: tls
      port: 18443 # `portBase` + 443: the instance's own port behind 443
      protocol: HTTPS
      hostname: "*.shop.example.com"
      tls: {certificateRefs: [{name: shop-tls}]}
      allowedRoutes:
        namespaces:
          from: Selector
          selector: {matchLabels: {clan.lol/ingress-front: allow}}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: shop, namespace: shop}
spec:
  parentRefs: [{kind: ListenerSet, name: shop, namespace: certs}]
  hostnames: [www.shop.example.com]
  rules: [{backendRefs: [{name: web, port: 80}]}]
```

Admission rules refuse what is the entry machine's, and objects of the
instance in a namespace without the label (`specs/ingress.md` §6.6).
Taking the label away is not immediate: Cilium shuts the pods some time
later, 9 to more than 30 s in tests (`ingress-gitops`, IO11).

## The network to a backend

An entry machine reaches a backend on another machine over a network
both are in: a shared LAN, else the one VPN, such as the tailnet. The port
opens for the entry machines on that network only. `network` names
another one:

```nix
roles.backend.machines.nas.settings.endpoints.files = {
  hostnames = ["files.example.com"];
  port = 8080;
  network = "tailnet"; # a `headscale` instance both are clients of
};
```

A machine that may hold a floating address needs `addresses`: Traefik
then never answers on the machine's own.

## Certificates

| Source | When |
|---|---|
| `acme` with `http` (the default without a `cluster`) | exact hostnames; the issuer reaches port 80. No DNS token |
| `acme` with `tls-alpn` (the default with a `cluster`) | exact hostnames; the issuer reaches port 443. No DNS token |
| `acme` with `dns` | a wildcard. The provider's variables are a prompted clan var |
| `var` | a certificate you hold: a prompted clan var |

`certificates.names` sets the source for one hostname or one wildcard.

Point DNS at the machine before you deploy a new name. With `tls-alpn`
a name that points elsewhere uses up Let's Encrypt's five failures an
hour at once; with `http` it fails once and waits (D258).
The timer `ingress-<instance>-acme-retry` orders missing names again,
every 15 minutes at first, so a corrected record needs no deploy.

## The export a service declares

Any clan service asks to be fronted with `ingress_backend`:

```nix
exports = mkExports {
  ingress_backend.endpoints.control = {
    hostnames = ["hs.example.com"];
    port = 8085;
    tag = "public";
  };
};
```

An endpoint with the same name on several machines is one backend with
several servers.

The machine needs the role `backend` for its port to open, unless the
service opens it itself, as `headscale`, `mdmesh` and `odoo` do
(`services/ingress/consumer.nix`, `specs/ingress.md` §7.3).

On the tailnet the port opens for the entry machine's tag only, never for
a person's device. A machine that is in the tailnet already gets its new
tags from you, once, on the Headscale server:
`headscale nodes tags set <node> <all its tags> --force`.

A site that answers a wrong password with 200 tells CrowdSec so, or
nobody counts the guesses:

```nix
failedLogin = { path = "/web/login"; status = 200; };
```

## Middlewares

Shared ones, and all of a host site's, are defined here in Nix, each as
Traefik's file provider writes it. One app's own in a cluster stays a
`Middleware` object there. A host site never names a cluster object
(D213).

## Logins and the dashboard

```nix
roles.entry.machines.gate.settings = {
  # the middleware `admin`, for any endpoint
  logins.admin = {};          # prompt = true: type the password
  dashboard = {
    enable = true;
    hostname = "traefik.example.com";
    sources = ["100.64.0.0/10"];   # recommended: the tailnet only
  };
};
```

The password is generated and never deployed; the machine gets its hash:

```
clan vars get gate ingress-front-login-admin/password
```

## TCP and UDP

An entry point is a public port of the instance. A backend takes it
whole:

```nix
roles.entry.machines.gate.settings.entryPoints = {
  postgres.port = 5432;
  game = {
    port = 27015;
    protocol = "udp";
    addresses = ["2001:db8::a"]; # null: every address of the instance
  };
};
roles.backend.machines.db.settings.endpoints.postgres = {
  port = 5432;
  protocol = "tcp";
  entryPoint = "postgres";
};
```

- One port number may be several entry points: TCP and UDP, and each on
  its own address.
- A new entry point restarts the instance's Traefik, some 3 s dark.
  Where that matters, give layer 4 an instance of its own.
- TLS that the service ends itself needs no entry point:
  `tls = "passthrough"` with its hostnames shares port 443.
- The service sees the entry machine as the sender. `proxyProtocol = 2`
  tells it the client's address, if it speaks the PROXY protocol. It
  must take that from the entry machines only. UDP has no such thing.
- Several machines with one endpoint share the connections. For TCP a
  dead one is left out after some 2 s. Traefik has no such check for
  UDP: its share of new sessions is lost until it is back.
- A UDP session ends after `idle` seconds of silence (30). Raise it for
  a protocol with longer pauses.

## Behind a CDN: who may come in

```nix
roles.entry.machines.gate.settings = {
  addresses.ipv6 = ["node"];
  sources = ["set:cloudflare"]; # its published ranges, pinned in pkgs
  clientAuth = {
    mode = "require";
    ca = builtins.readFile ./origin-pull-ca.crt; # of YOUR zone
  };
  trustedProxies = ["set:cloudflare"]; # the client is in its header
  crowdsec.remediation = "plugin"; # bans act in Traefik
  http3.enable = false; # a CDN does not speak it to an origin
  acme.challenge = "dns"; # port 443 is closed to the issuer
};
```

- `sources` is checked in the firewall, on every port of the instance.
  A family without an entry is closed.
- An instance is behind the CDN as a whole or not at all: there is no
  exception per hostname. Give the names anyone may reach an instance of
  their own, on another address. Both may serve the same cluster.
- `clientAuth` asks for a certificate on every HTTPS site, the
  cluster's too. Use the zone's own certificate: with the CDN's shared
  one every customer of the CDN gets in.
- `trustedProxies`: the client is the last address in the CDN's
  `X-Forwarded-For`, for the access log, bans, `limits.rate` and
  `dashboard.sources`. A middleware of your own needs
  `ipStrategy.depth = 1`. The other forwarded headers are dropped: a
  client could have written them.
- `crowdsec.remediation = "plugin"`: a banned client gets 403 on every
  HTTPS site. The firewall sees only the CDN, so it cannot ban there.
  While the Local API is away the bans stay and everybody else is
  served.

## A cluster

**Not usable today.** Every cluster is on the tailnet (D300), and there
`entry.cluster` is refused: public Services go through `edge`
(`specs/tailnet-services.md` §6). The code stays for a proxy in front of a
cluster on the tailnet, which is not built.

An instance reads one cluster: name the k3s instance and the
namespaces.

```nix
roles.entry.machines.gate.settings = {
  cluster = "prod";
  scope.namespaces = ["web"];
  gateway.listeners = {
    wild = {
      hostname = "*.example.com";
      secret = "wildcard-tls"; # in the first namespace; cert-manager's
    };
    vault = {
      hostname = "vault.example.org";
      tls = "passthrough"; # a TLSRoute to the pod with the certificate
    };
  };
};
```

The k3s service then makes the namespaces, the CRDs of the Gateway API,
the GatewayClass and the Gateway `ingress-<instance>`, and the right to
read. You write routes, in those namespaces:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: app, namespace: web}
spec:
  parentRefs: [{name: ingress-front, namespace: web, sectionName: wild}]
  hostnames: [app.example.com]
  rules:
    - backendRefs: [{name: app, port: 8080}]
```

- **Deploy the cluster's servers first, then the entry machine.** The
  API server reads the instance's token at its start only.
- Traefik reaches a pod on the address families of its Service. Visitors
  on IPv6 need no dual-stack Service: Traefik takes both families.
- `edge` may run beside it on the cluster's servers, for Services with
  public addresses of their own (`specs/ingress.md` §12.2).
- The entry machine reaches every pod of the named namespaces, and no
  other pod. The label on them, `clan.lol/ingress-<instance>=allow`,
  does it. The internet still reaches none.
- The token reads those namespaces, their Secrets included, and writes
  nothing but the status of routes. So never name a namespace with
  Secrets the entry machine must not see.
- A route leads to Services of its cluster only: never to Traefik's own
  API or to a service of the entry machine.
- **Traefik's own objects** (IngressRoute, Middleware, ...) work with
  `spec.ingressClassName: ingress-<instance>`. Turn them off with
  `providers.crd.enable = false`. Kubernetes Ingress objects are not read.
- **A middleware from Nix** (`middlewares.<name>`, a login too) is
  `<name>@file` in an IngressRoute. An HTTPRoute takes it through a
  Middleware object of its namespace with
  `chain.middlewares: [{name: <name>@file}]`.
- Admission rules in the cluster refuse what would take something of the
  entry machine: a hostname of its own sites, its certificate account,
  its default TLS options, an entry point a host service uses. The
  message of `kubectl apply` says which.
- With the API server away everything is served as it was. Host sites
  need nothing of the cluster, also after a restart.
- **A listener's certificate from a clan var** (a CDN's origin
  certificate, a private CA): `certificate = "var"` instead of `secret`.
- **cert-manager's DNS token from a clan var**: `dnsTokenSecret = {};`
  writes the Secret `cert-manager/ingress-dns-token`, key `token`. Only
  the cluster's first server has the value.
- **Certificates by cert-manager**: install it by GitOps with
  `config.gatewayAPI.enabled`, write a ClusterIssuer, and set
  `gateway.annotations."cert-manager.io/cluster-issuer" = "<issuer>"`.
  It then makes the certificate of EVERY listener that ends TLS. A new
  certificate is served without a restart.
- **A name whose DNS you do not control** (a tenant's own domain): order
  its certificate over HTTP. Port 80 redirects everything to HTTPS but
  `/.well-known/acme-challenge/`, which is left to the cluster's routes.
  The solver of the ClusterIssuer attaches to the Gateway's listener
  `http`:

  ```yaml
  solvers:
    - http01:
        gatewayHTTPRoute:
          serviceType: ClusterIP # the default, NodePort, is refused here
          parentRefs:
            - {kind: Gateway, name: ingress-front, namespace: web, sectionName: http}
  ```

  The name must point at the instance first. No wildcard this way: that
  needs DNS. Not with `clientAuth`: there port 80 only redirects. Nor
  for the names an instance gets through `behind`: port 80 of a shared
  address is the front's.
- Who may write in the instance's namespaces can put a site of the entry
  machine out of service, with a certificate for its name. If you do not
  trust them that far, give the host sites an instance of their own.
- Taking an instance away leaves the namespaces and the CRDs: deleting
  them would delete what is inside.

### Several clusters

One instance reads one cluster. Give each cluster its own instance, with
its own `portBase` and its own IPv6 address. For one shared IPv4 address,
put them behind a front instance:

```nix
front.roles.entry.settings.addresses.ipv4 = ["node"];
shop.roles.entry.settings = {
  cluster = "prod";
  scope.namespaces = ["web"];
  portBase = 28000;
  addresses.ipv6 = ["2001:db8::2"]; # its own; may be empty
  behind.instance = "front"; # IPv4 comes through it
  http3.enable = false;
};
```

- The front passes TLS on by hostname. The certificate, the token and the
  middlewares stay with the cluster's instance, and it sees the client's
  address.
- The names come from the listeners and host sites. Name others in
  `behind.hostnames`.
- `sources` must be on the front too: an evaluation error says so.
- HTTPS only: a TCP or UDP entry point needs an address of the instance's
  own.
- While the front is down, so is the shared address, for all of them.

## CrowdSec

On by default: it reads the access logs of the machine's instances and
bans a scanner for four hours, on every port but sshd's and Tailscale's.
Its rules are
pinned in external-systems/pkgs; no rule is fetched at run time.

- `crowdsec.localApi = "<machine>"` shares bans between entry machines.
- `crowdsec.never` lists addresses that are never banned: put your own
  office or VPN there.
- `crowdsec.neverFor."<hostname>"` does the same for one site: what these
  addresses ask of it never counts towards a ban. A ban itself is for the
  whole machine, so a scan of another site still shuts them out of all.
- `crowdsec.location.enable = true` puts the country and the network into
  every alert, from DB-IP's free database ([DB-IP](https://db-ip.com),
  CC BY 4.0) in the closure.
- `crowdsec.community.enable = true` also bans the addresses of CrowdSec's
  community blocklist, before they do anything here. The machine of the
  Local API registers at `api.crowdsec.net` under a random name and
  fetches the list every two hours: the short one, at most 3000
  addresses. An innocent client
  behind a shared address can be on it: `never` exempts one. Is it on:
  `ingress-cscli capi status`; what it holds: `ingress-cscli decisions
  list -a --origin CAPI`.
- `crowdsec.community.share = true` reports to CrowdSec whom its rules
  caught here: the address with its country and network, the rule and the
  times. Never a request, a ban by hand or an address of `never`. Free
  accounts that report regularly get 15000 addresses in place of 3000;
  CrowdSec decides that and names no threshold, so a quiet server may stay
  on the short list. How many it holds:
  `ingress-cscli metrics show decisions`.
- `crowdsec.ssh.enable = true` also reads the machine's sshd, and a ban
  then closes sshd's port too. A login that succeeds never counts. Put
  the addresses you administer from into `never`, the tailnet's ranges
  among them: when your address changes, six failed logins from the new
  one are a ban. Back in: the tailnet, another address, four hours, or
  the provider's console and `ingress-cscli decisions delete --ip <address>`.
- `crowdsec.exemptPorts.tcp = [22998]` keeps a port open to banned
  addresses, for a service that proves its clients itself (a remote
  builder's sshd, whose log is not read).
- An IPv6 client is counted and banned as its /64.

| Task | Command, on any entry machine, as root |
|---|---|
| Who is banned | `ingress-cscli decisions list` |
| Why | `ingress-cscli alerts list` |
| Lift a ban | `ingress-cscli decisions delete --ip <address>`; for an IPv6 client the network's first address, as listed |
| Ban by hand | `ingress-cscli decisions add --ip <address> --duration 24h --reason <why>` |

A ban for a range of IPv4 addresses does not work: the firewall bouncer
takes its first address only.

### Envoy in a cluster

One machine outside the cluster reads the proxy's log through the
Kubernetes API; the cluster's servers only drop.

```nix
inventory.instances.guard = {
  module = { name = "ingress"; input = "clanServices"; };
  roles.reader.machines.monitor.settings = {
    cluster = "prod";                       # the k3s or rke2 instance
    proxies.web = {
      namespace = "envoy-gateway-system";
      selector = "app.kubernetes.io/component=proxy";
    };
  };
  roles.bouncer = {
    settings.localApi = "monitor";
    machines = { server-0 = { }; server-1 = { }; server-2 = { }; };
  };
};
```

- The reader must be in the cluster's tailnet, where it finds the
  cluster by itself. It may be an entry machine of another instance too: the engine
  is shared.
- On the tailnet the machines get tags of their own from Headscale's
  policy. A machine that is in the tailnet already keeps its old tags.
  Give it all it should have, on Headscale's server, after that server's
  deploy: `headscale nodes tags set <node> <tag>,<tag>` replaces the list.
  It asks first when the machine belongs to a user: tags end that for good.
- A new gateway with the label needs no deploy. A new namespace does, on
  the reader and the cluster's servers.
- Keep other pods out of that namespace: who writes a log there can have
  anybody banned.
- The first deploy changes the API servers' options: they restart, so
  deploy one server at a time, the servers before the reader.
- The bans work where the public link is not one of Cilium's devices, as
  on an entry (`edge`). Behind a CDN they do nothing.

## On the machine

| What | Where |
|---|---|
| The unit | `ingress-<instance>.service`; a new site reloads it, other changes restart it |
| The rendered routes | `/etc/ingress/<instance>/` |
| The access log | `/var/log/ingress/<instance>/access.log` (JSON, rotated daily) |
| ACME's account and keys | `/var/lib/ingress-<instance>/acme.json` |
| Missing certificates | `systemctl start ingress-<instance>-acme-retry` orders them now |
| Health | `curl http://127.0.0.1:18090/ping` (`portBase` + 90) |
| CrowdSec | `ingress-crowdsec.service` (the engine, the Local API), `ingress-bouncer.service`, `ingress-bans.service` (`nft list table inet ingress-bans`) |
| Metrics | `curl http://127.0.0.1:18091/metrics` (`portBase` + 91); `metrics.sources` opens it to a scraper |
