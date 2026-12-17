# headscale: the current contract

The contract of the `headscale` service, as built in
`services/headscale/default.nix`. Decisions D102 and D121 (`specs/decisions.md`).
Use case UC6 (`specs/use-cases.md`): Headscale is a systemd service on a
machine outside Kubernetes. Status words: `planned`, `built`, `proven`
(`specs/decisions.md` §1).

## 1. Model

- A self-hosted Tailscale control server (Headscale) and its clients
  (Tailscale), so an admin reaches fabric-only services (Grafana, the
  kube API) from anywhere, with no SSH tunnel.
- Two roles: `server` (Headscale, at most one per instance) and
  `client` (Tailscale, logged in to the instance's server).
- A client-only instance names a server outside this clan
  (`loginServer`): another clan (home) joins a tailnet that an infra
  clan serves. The two clans share a URL and a pre-auth key, never
  vars, imports or inventory.
- Tailscale stays beside the fabric (`specs/use-cases.md`): it never
  carries fabric traffic, and netif registers it as an owner of its
  links (N6, N11).
- One Headscale and one tailscaled per machine: a machine is the server
  of at most one instance and a client of at most one instance.

Status of the whole file: `proven` by the VM suite `headscale` (`HEADSCALE_OK`) and nix-unit, where §8 names a proof; `built` elsewhere.

## 2. Options

`server`:

| Option | Default | Meaning |
| --- | --- | --- |
| `serverUrl` | (required) | The URL clients log in to, `https://<name>` |
| `port` | `443` | Port Headscale itself listens on, both families |
| `tls.mode` | `"letsencrypt"` | `letsencrypt` (§3) or `files` |
| `tls.certFile`, `tls.keyFile` | `null` | `files`: certificate and key paths |
| `baseDomain` | (required) | MagicDNS domain; must not contain the server's host name |
| `nameservers` | Cloudflare's four | Resolvers handed to clients (when `overrideLocalDns`) |
| `overrideLocalDns` | `true` | `false`: split DNS, only `baseDomain` goes to MagicDNS (D123) |
| `extraRecords` | `[]` | MagicDNS records `{ name, type (A, AAAA), value }`, e.g. Grafana's fabric address |
| `users` | `[]` | Headscale users beside the instance's own (`<instance>`), e.g. `home` for another clan's clients |
| `derp.enable` | `true` | Headscale's own DERP relay and STUN |
| `derp.stunPort` | `3478` | STUN port (UDP) |
| `derp.tailscaleRelays` | `false` | Also offer Tailscale's public relays |
| `connLimit.enable` | `true` | Per-source limits in the iptables firewall (D124) |
| `connLimit.tcpPerMinute`, `tcpBurst` | `30`, `60` | New TCP connections to `port` per source |
| `connLimit.stunPerSecond`, `stunBurst` | `20`, `100` | STUN packets per source |
| `ci.enable` | `true` | Offer the CI tag in the generated policy (§5, D121) |
| `ci.tag` | `"tag:ci"` | The tag of CI nodes (their pre-auth key carries it) |
| `ci.reach` | `["tag:cache:8080"]` | What CI nodes may reach: the attic port (`specs/attic.md`) |
| `policy` | `null` (§5) | The whole policy (HuJSON as attrs); `null` takes the generated one |

`client`:

| Option | Default | Meaning |
| --- | --- | --- |
| `loginServer` | `null` (the instance's server's `serverUrl`) | URL to log in to; required in a client-only instance |
| `authKeyFile` | `null` (the instance's shared clan var; on the server, a key it makes itself) | A file holding the pre-auth key |
| `tags` | `[]` | Tags the node carries (`tag:cache` on the attic server); they come from its pre-auth key (§4) |
| `advertiseRoutes` | `[]` | Prefixes this machine routes into (a subnet router) |
| `forwardTo` | `[]` | Guard groups the routed traffic may enter (§5) |
| `acceptRoutes` | `false` | Use the subnet routes others advertise |
| `acceptDns` | `true` | Use MagicDNS |

## 3. TLS: Headscale serves it, no proxy

- Headscale terminates TLS itself on `port`; no nginx, no Caddy.
- `letsencrypt`: Headscale's built-in ACME client, challenge
  `TLS-ALPN-01` on the same port, hostname from `serverUrl`. It needs the
  port reachable from the internet and nothing else: no DNS token on
  the machine.
- `files`: the operator's certificate (VM suites, a private CA).
- A Cloudflare Origin CA certificate is not an option: only Cloudflare's
  proxy trusts it, and Headscale (with its DERP relay) cannot sit behind
  that proxy. Its DNS records are DNS-only.
- Below port 1024, nixpkgs' module grants `CAP_NET_BIND_SERVICE` and
  nothing more.

## 4. Joining

- Every client of an instance reads one shared clan var,
  `headscale-<instance>-authkey` (prompt `authkey`, hidden, persisted):
  a reusable pre-auth key of the instance's user. The owner creates it
  once on the server (`headscale preauthkeys create --reusable
  --expiration 8760h --user <id>`), stores it in 1Password, and fills the
  var from there (`clan vars set`, stdin).
- `tailscaled-autoconnect` logs in with it at boot when the node is not
  logged in, and only when the key file exists: without it nixpkgs'
  autoconnect falls back to an interactive login and leaves a pending
  registration on the server (found in the suite). A wrong key leaves
  the node out; nothing else changes.
- `tailscale up` names every setting the service makes (the `set`
  flags too): an `up` that leaves one out is refused, and the refusal
  prints the whole command, auth key included, into the journal.
- Another clan's clients use a key of another user (`users`), so the
  policy can tell them apart.
- The instance's server is also its client with no var (D121): a
  oneshot, `headscale-<instance>-self-key`, makes a single-use key of
  the instance's user, valid one hour and carrying the node's `tags`,
  before `tailscaled-autoconnect`.
- Tags come from the pre-auth key only. Headscale 0.29 refuses
  `--advertise-tags` on a key join ("requested tags are invalid or not
  permitted"; found in the suite), so the service never passes it. A
  tagged client off the server needs a key made with `--tags`. A key that waits
  for the server to exist is never needed (AT01).
- CI runners (GitHub Actions) join with a reusable, ephemeral key
  tagged `ci.tag`, made by hand (`headscale preauthkeys create
  --reusable --ephemeral --tags tag:ci --expiration 2160h --user <id>`)
  and kept as the org secret `HEADSCALE_CI_AUTHKEY`. An ephemeral node
  leaves the tailnet when it logs out or goes away (AT10).

## 5. Routes, policy and the guards

- A client with `advertiseRoutes` is a subnet router
  (`useRoutingFeatures = "server"`), and Tailscale masquerades what it
  forwards (its default `--snat-subnet-routes`), so replies come back to
  the router without a route on the far side.
- The generated policy (D121):
  - the instance's users (`<user>@`) and the tags of the instance's
    clients reach every node (admins only join: the keys are the gate). The rule
    names them and never `*`, so a CI node is not in it; a tagged node
    belongs to no user;
  - CI nodes (`ci.tag`) reach `ci.reach` and nothing else: the attic
    port on `tag:cache` nodes (AT02 to AT04);
  - every client tag, the CI tag and the tags in `ci.reach` are owned by
    the instance's user (`tagOwners`);
  - routes the instance's clients advertise are approved automatically
    when the advertising node belongs to the instance's user or carries
    a client tag. A node of another user (another clan) may not
    approve routes.
- The guards (`specs/guards.md`) drop forwarded traffic unless a pair
  names both groups. A subnet router puts `tailscale0` in the guards'
  `tailscale` group and adds one pair `tailscale` → each `forwardTo`
  group. Nothing else is forwarded: no pair back from the fabric into
  the tailnet (replies pass as established flows).
- `forwardTo` without `advertiseRoutes` is an evaluation error.

## 6. DNS

- MagicDNS on: clients resolve `<machine>.<baseDomain>` and the
  `extraRecords` through Tailscale's resolver.
- `baseDomain` must not be the server's host or a parent of it
  (Headscale refuses to start otherwise): an evaluation error here.

## 7. Firewall

- The server opens `port` (TCP) and, with DERP, `stunPort` (UDP).
- A client opens Tailscale's UDP port for direct paths.
- Public DNS records and provider firewalls are the consumer's (an
  infra clan's terranix).

## 8. Suites

`headscale` (`services/headscale/tests/vm/default.nix`), clause D102:

| Id | Proves |
| --- | --- |
| HS01 | Headscale serves TLS on 443 itself (no proxy process) |
| HS02 | A node with a wrong key does not join (control: HS03) |
| HS03 | Both clients join with the instance key |
| HS04 | Clients reach each other over the tailnet, IPv4 and IPv6 |
| HS05 | The router's advertised route is approved by the policy alone |
| HS06 | A client reaches a host behind the router through the route |
| HS07 | Without the guard pair the router forwards nothing (control: HS06) |
| HS08 | MagicDNS answers an extra record |

The CI tag and the server's own join (D121) are proven by the `attic`
suite (`specs/attic.md` §7: AT01 to AT04, AT10).

Not provable in VMs (field checks of the consumer): Let's Encrypt
issuance (`TLS-ALPN-01` needs the internet), NAT traversal, DERP across
real networks.

## 9. Gaps

- Pre-auth keys are made by hand once per key lifetime (§4).
- No OIDC: the keys are the only gate.
- Exit nodes and Tailscale SSH are not offered. Tags: the CI tag and
  client tags only (D121).
