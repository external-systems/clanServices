# headscale: the current contract

The contract of the `headscale` service, as built in
`services/headscale/default.nix`. Decisions D102, D121, D123 to D128, D147 and D264 to D270 (`specs/decisions.md`).
Use case UC6 (`specs/use-cases.md`): Headscale is a systemd service on a
machine outside Kubernetes. Status words: `planned`, `built`, `proven`
(`specs/decisions.md` §1).

## 1. Model

- A self-hosted Tailscale control server (Headscale) and its clients
  (Tailscale): the one network between the clan's machines (D300). An
  admin reaches private services there (Grafana, the
  kube API) from anywhere, with no SSH tunnel.
- Three roles: `server` (Headscale, at most one per instance),
  `client` (Tailscale, logged in to the instance's server) and `relay`
  (DERP and STUN on another machine, any number, §12).
- A client-only instance names a server outside this clan
  (`loginServer`): another clan (home) joins a tailnet that an infra
  clan serves. The two clans share a URL and a pre-auth key, never
  vars, imports or inventory.
- It carries everything between the machines (`specs/tailnet.md`), and
  netif registers it as an owner of its
  links (N6, N11).
- One Headscale and one tailscaled per machine: a machine is the server
  of at most one instance and a client of at most one instance.

Status of the whole file: `proven` by the VM suite `headscale` (`HEADSCALE_OK`) and nix-unit, where §8 names a proof; `built` elsewhere.

## 2. Options

`server`:

| Option | Default | Meaning |
| --- | --- | --- |
| `serverUrl` | (required) | The URL clients log in to, `https://<name>` |
| `port` | `443` | Port clients connect to, both families: Headscale itself, or the proxy (`nginx` and `ingress` modes, must be 443) |
| `tls.mode` | `"letsencrypt"` | `letsencrypt` (§3), `files`, `nginx` (§3, D128) or `ingress` (§3, D212) |
| `tls.backendPort` | `8085` | `nginx`, `ingress`: Headscale's plain HTTP port, on loopback unless an entry machine is another machine |
| `tls.ingress.instance`, `tls.ingress.tag` | `null` | `ingress`: which instance fronts it; exactly one of the two |
| `tls.ingress.stun.ipv4`, `.ipv6` | `null` | `ingress` on another machine: this machine's public address for STUN (D196) |
| `tls.certFile`, `tls.keyFile` | `null` | `files`: certificate and key paths |
| `baseDomain` | (required) | MagicDNS domain; must not contain the server's host name |
| `nameservers` | Cloudflare's four | Resolvers handed to clients (when `overrideLocalDns`) |
| `overrideLocalDns` | `true` | `false`: split DNS, only `baseDomain` goes to MagicDNS (D123) |
| `extraRecords` | `[]` | MagicDNS records `{ name, type (A, AAAA), value }`, e.g. Grafana's address |
| `names.<name>` | `{}` | Machines a name stands for, one at a time, found at run time (§13) |
| `people.<group>.users`, `.reach` | `{}` | People in groups and what their devices reach (§13) |
| `users` | `[]` | Headscale users beside the instance's own (`<instance>`), e.g. `home` for another clan's clients |
| `derp.enable` | `null` (while the instance has no `relay`) | Headscale's own DERP relay and STUN |
| `derp.stunPort` | `3478` | STUN port (UDP) |
| `derp.tailscaleRelays` | `false` | Also offer Tailscale's public relays |
| `connLimit.enable` | `true` | Per-source limits in the firewall, nftables or iptables (D124, §7) |
| `connLimit.tcpPerMinute`, `tcpBurst` | `30`, `60` | New TCP connections to `port` per source |
| `connLimit.stunPerSecond`, `stunBurst` | `20`, `100` | STUN packets per source |
| `ci.enable` | `true` | Offer the CI tag in the generated policy (§5, D121) |
| `ci.tag` | `"tag:ci"` | The tag of CI nodes (their pre-auth key carries it) |
| `ci.reach` | `["tag:cache:8080"]` | What CI nodes may reach: the attic port (`specs/attic.md`) |
| `restrictedTags.<tag>.reach` | `{}` | Tags of other fleets' machines and what each may reach (D126, §5) |
| `ephemeralTimeout` | `"30m"` | An ephemeral node offline this long is deleted; more than 65s (D126) |
| `policy` | `null` (§5) | The whole policy (HuJSON as attrs); `null` takes the generated one |

`client`:

| Option | Default | Meaning |
| --- | --- | --- |
| `loginServer` | `null` (the instance's server's `serverUrl`) | URL to log in to; required in a client-only instance |
| `authKeyFile` | `null` (the instance's shared clan var; with tags, the machine's own; on the server, a key it makes itself) | A file holding the pre-auth key |
| `tags` | `[]` | Tags the node carries (`tag:cache` on the attic server); they come from its pre-auth key (§4). Tags the clan's services export come on top (§5) |
| `user` | `null` | The person whose device this is, one of the server's `people`; never beside a tag (§13) |
| `mtu` | `1360` | MTU of `tailscale0`, the same on every machine of a clan; 1280 to 1420 |
| `advertiseRoutes` | `[]` | Prefixes this machine routes into (a subnet router) |
| `forwardTo` | `[]` | Guard groups the routed traffic may enter (§5) |
| `acceptRoutes` | `false` | Use the subnet routes others advertise |
| `acceptDns` | `true` | Use MagicDNS |
| `trustInterface` | `false` | Accept everything arriving on `tailscale0` (the policy still gates) |
| `systray` | `null` (on a graphical desktop) | `tailscale systray` in every graphical session (D125) |
| `operatorFollowsSession` | `null` (when the tray runs) | The session's user becomes the operator through a one-command sudo rule (D125) |
| `groForwarding` | `null` (on a subnet router) | UDP GRO forwarding on the default-route link (D125) |
| `clanNetwork.enable` | `true` | Export the machine as a peer of the instance's clan network (§9, D147) |
| `clanNetwork.domain` | `null` (the server's `baseDomain`) | The MagicDNS domain; a client-only instance must name it to export a peer |
| `clanNetwork.user` | `null` (root) | SSH user of the clan CLI over the tailnet |
| `clanNetwork.port` | `22` | SSH port of the clan CLI over the tailnet |

## 3. TLS: Headscale serves it, the machine's nginx, or `ingress`

- By default Headscale terminates TLS itself on `port`; no nginx, no Caddy.
- `letsencrypt`: Headscale's built-in ACME client, challenge
  `TLS-ALPN-01` on the same port, hostname from `serverUrl`. It needs the
  port reachable from the internet and nothing else: no DNS token on
  the machine.
- `files`: the operator's certificate (VM suites, a private CA).
- A Cloudflare Origin CA certificate is not an option: only Cloudflare's
  proxy trusts it, and Headscale (with its DERP relay) cannot sit behind
  that proxy. Its DNS records are DNS-only.
- Below port 1024, Headscale's module grants `CAP_NET_BIND_SERVICE` and
  nothing more.
- `nginx` (D128): Headscale's own TLS takes 443 on every address, so a
  machine with other sites lets nginx terminate TLS instead. Headscale
  listens on `127.0.0.1:tls.backendPort` (plain HTTP) and believes
  `X-Forwarded-For` from loopback only (`trusted_proxies`). The service
  declares nginx's virtual host for `serverUrl`'s host: a certificate
  from NixOS's ACME client (`HTTP-01` on 80), HTTP redirected to HTTPS,
  websocket upgrades (the control protocol upgrades a POST; `/derp` is
  upgraded too), no buffering, an hour of quiet. Other modules add their
  own virtual hosts to the same nginx. The consumer accepts Let's
  Encrypt's terms and names an email (`security.acme`); both are
  asserted. `port` must stay 443. STUN stays on Headscale's UDP port.
- `ingress` (D212): an instance of the `ingress` service holds the
  hostname and its certificate, on this machine or another. The service
  exports the endpoint `headscale-<instance>`.
  - The entry on this machine: Headscale on loopback, as with nginx.
  - The entry on another machine: Headscale on every address, its port
    opened by this service for the entry machines only (D218), on the
    network both are in (`tls.ingress.network`, D223). Headscale
    believes `X-Forwarded-For` from their addresses there; without a
    known address: an evaluation error.
  - STUN cannot pass a proxy (D196). With the entry on another machine
    the relay map has two nodes: the relay on the hostname (through the
    entry), and a node for STUN only with this machine's own address.
  - `connLimit` does not count TCP here: every source is the entry
    machine. The STUN limit stays.

## 4. Joining

- Every client of an instance reads one shared clan var,
  `headscale-<instance>-authkey` (prompt `authkey`, hidden, persisted):
  a reusable pre-auth key of the instance's user. The owner creates it
  once on the server (`headscale auth keys create <instance>
  --reusable --expiry 8760h`), stores it in 1Password, and fills the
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
  before `tailscaled-autoconnect`. A key has one owner: the
  tags if there are any, else the user.
- Tags come from the pre-auth key only. Headscale refuses
  `--advertise-tags` on a key join ("requested tags are invalid or not
  permitted"; found in the suite), so the service never passes it. A
  tagged client off the server has a clan var of its own,
  `headscale-<instance>-machine-authkey`. `headscale-<instance>-key
  <machine>` on the server prints its key: used once, valid seven days,
  with the tags of the inventory (D266). A key that waits
  for the server to exist is never needed (AT01).
- CI runners (GitHub Actions) join with a reusable, ephemeral key
  tagged `ci.tag`, made by hand (`headscale auth keys create tag:ci
  --reusable --ephemeral --expiry 2160h`)
  and kept as the org secret `HEADSCALE_CI_AUTHKEY`. An ephemeral node
  leaves the tailnet when it logs out or goes away (AT10).
- Machines of another fleet (an infra clan's terranix machines) join
  with a reusable, ephemeral key of a restricted tag (D126):
  `headscale auth keys create tag:infra-test --reusable --ephemeral
  --expiry 2160h`, kept in that fleet's
  1Password vault. The fleet's clan runs a client-only instance
  (`loginServer`) and fills the shared var from there. Headscale deletes
  such a node after `ephemeralTimeout` offline (HS13); a machine that
  boots again joins again with the same key.
- The autoconnect retries every 5 s while the server is unreachable.
- A client is self-contained (D125): the tray, the operator rule and
  the GRO tuning come with the role, so a fleet needs this repo only.

## 5. Routes, policy and the guards

- A client with `advertiseRoutes` is a subnet router
  (`useRoutingFeatures = "server"`), and Tailscale masquerades what it
  forwards (its default `--snat-subnet-routes`), so replies come back to
  the router without a route on the far side.
- The generated policy (D121), without `people` (with it: §13):
  - the instance's users (`<user>@`) and the tags of the instance's
    clients reach every node (admins only join: the keys are the gate). The rule
    names them and never `*`, so a CI node is not in it; a tagged node
    belongs to no user;
  - CI nodes (`ci.tag`) reach `ci.reach` and nothing else: the attic
    port on `tag:cache` nodes (AT02 to AT04);
  - each restricted tag (`restrictedTags`, D126) reaches its `reach`
    and nothing else, like the CI tag, even when an instance client
    carries it (HS12);
  - every client tag, the CI tag, the restricted tags and the tags in
    their reach are owned by the instance's user (`tagOwners`);
  - routes the instance's clients advertise are approved automatically
    when the advertising node belongs to the instance's user or carries
    a client tag. A node of another user (another clan) may not
    approve routes.
- What the clan's services ask for (D266, `lib/tailnet-interface.nix`): a
  service exports `tailnet.tags`, `grants` and `routes`, and the server
  writes them into the one policy. A tag from an export reaches what the
  grants name and nothing else, nobody owns it, and only the named tags
  may announce a route (HP01 to HP04). A tag that a client's own `tags`
  also name stays narrow. With `policy` set, nothing is added to it.
- The generated policy gives every node `cache-network-maps` (D268): the
  node keeps the last network map on its disk and starts from it when
  Headscale does not answer. A machine that runs or reboots needs no
  Headscale; joining, a new route and a policy change do. **A reboot
  needs a relay on another machine** (§12): a restarted Tailscale has a
  new discovery key, and the others learn it from Headscale or through a
  relay. With Headscale's own relay as the only one, the rebooted node
  knew its peers and reached none (found in the suite). With both relays
  it failed too: the saved map names the relay a peer sat on, and that
  was the dead one. So Headscale's own relay is off beside others.
- The guards (`specs/guards.md`) drop forwarded traffic unless a pair
  names both groups. A subnet router puts `tailscale0` in the guards'
  `tailscale` group and adds one pair `tailscale` → each `forwardTo`
  group. Nothing else is forwarded: no pair back from the groups into
  the tailnet (replies pass as established flows).
- `forwardTo` without `advertiseRoutes` is an evaluation error.

## 6. DNS

- MagicDNS on: clients resolve `<machine>.<baseDomain>` and the
  `extraRecords` through Tailscale's resolver. `names` (§13) are records
  too, kept in a file Headscale reads again when it changes.
- `baseDomain` must not be the server's host or a parent of it
  (Headscale refuses to start otherwise): an evaluation error here.

## 7. Firewall

- The server opens `port` (TCP; not in `ingress` mode), 80 in `nginx`
  mode, and, with DERP,
  `stunPort` (UDP).
- Per-source limits (`connLimit`, D124) drop a source's new TCP
  connections and STUN packets over the rate. nftables: an own table
  `inet headscale-<instance>`, one dynamic set per protocol and family
  (an IPv6 key is the source's /64), its input chain at priority
  `filter - 10`, before the NixOS firewall's chain (that chain's extra
  input rules come after its port accepts, too late to limit). iptables:
  `hashlimit` rules inserted at the top of `nixos-fw`. In `nginx` mode
  the TCP limit counts every connection to 443, whatever site it is for
  (D128); port 80 is not limited (ACME's `HTTP-01` checks).
- A client sets reverse-path filtering to loose (replies from the
  tailnet arrive by policy routing) and trusts `tailscale0` only with
  `trustInterface`.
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

Clauses D123 to D126:

| Id | Proves |
| --- | --- |
| HS09 | Split DNS: only `baseDomain` goes to MagicDNS, the LAN resolver stays (D123) |
| HS10 | Under nftables, a source over the connection rate is dropped; another source and a joined session are not (D124) |
| HS11 | A desktop user makes itself the operator through its sudo rule, not another user; the operator changes settings without sudo (D125) |
| HS12 | A restricted tag reaches nothing beyond its list; the instance's user reaches it (D126) |
| HS13 | An ephemeral node offline past `ephemeralTimeout` is deleted (D126) |

`headscale-nginx` (`services/headscale/tests/vm/nginx.nix`), clause D128.
The node swaps the virtual host's ACME certificate for a self-signed
one (no internet); the rest is the service's rendering:

| Id | Proves |
| --- | --- |
| HN01 | nginx listens on 80 and 443, Headscale on `127.0.0.1:8085` only; HTTP redirects to HTTPS |
| HN02 | The backend port is not reachable from another machine (control: loopback) |
| HN03 | A client joins through nginx and reaches the server over the tailnet, both families |
| HN04 | The embedded DERP relay answers through nginx |
| HN05 | A second site on the same nginx answers on 443 |
| HN06 | The per-source limit drops a source over the rate before nginx; another source and the joined session are not affected |

`headscale-ingress` (`services/headscale/tests/vm/ingress.nix`), clauses
D212 and D196: the entry on another machine than Headscale, with a read
timeout of 5 s:

| Id | Proves |
| --- | --- |
| HI01 | Headscale's plain port is closed to other machines (control: the entry machine) |
| HI02 | A client joins through the entry machine and reaches the server over the tailnet, both families |
| HI03 | The relay's traffic passes the entry machine |
| HI04 | STUN answers with the client's own address |
| HI05 | The control and relay connections outlive the read timeout; a request that never arrives is cut by it |

`headscale-front` (`services/headscale/tests/vm/front.nix`), clauses D212,
D196, D187, D285 and D286: Headscale, its entry and CrowdSec on one
machine, with a second sshd on an exempt port:

| Id | Proves |
| --- | --- |
| HF01 | Headscale's plain port is closed to other machines (control: the machine itself) |
| HF02 | Two clients join through Traefik |
| HF03 | Two clients with no direct path talk by the relay behind Traefik |
| HF04 | STUN answers with the client's own address |
| HF05 | Control and relay connections stay open through 240 s of quiet, the read timeout is 5 s |
| HF06 | After a restart of Traefik every client is back by itself |
| HF07 | Before a ban every address reaches 443 and 22 |
| HF08 | A scanner of the site reaches neither 443 nor 22 (controls: another address; the same scan without CrowdSec) |
| HF09 | A guesser of SSH logins reaches neither (the same controls) |
| HF10 | An address of `never` that does both is not banned (control: the other two are) |
| HF11 | A banned address still reaches the exempt port |
| HF12 | Failed logins at the other sshd ban nobody (control: the same at the machine's own) |
| HF13 | Ten logins, each with four wrong keys first, are no ban (control: the engine without that rule) |
| HF14 | A banned address keeps its tailnet, on the direct path (control: without the open port it is cut) |
| HF15 | Headscale, its relay and SSH work while CrowdSec is killed, and start without it |
| HF16 | CrowdSec has its bans again when it is back |

The CI tag and the server's own join (D121) are proven by the `attic`
suite (`specs/attic.md` §8: AT01 to AT04, AT10).

`headscale-policy` (`services/headscale/tests/vm/policy.nix`), clauses D266
and D267:

| Id | Proves |
| --- | --- |
| HP01 | A key from the key command gives each machine the tags of the inventory |
| HP02 | The command gives no key for a machine without tags |
| HP03 | A tag reaches what its grant names: no other port, not back, not from another cluster (control: the granted port, both families) |
| HP04 | A route its tag may announce is approved, another is not |
| HP05 | `tailscale0` has the clan's MTU and the long send queue |
| HP06 | With no direct path the traffic takes the relay |
| HP07 | Headscale tells the relay yes for its own machines and no for a stranger |

`tailnet-headscale-down` (`services/headscale/tests/vm/down.nix`), clauses
D268 and D269. The machine with Headscale is off, a relay on another machine runs:

| Id | Proves |
| --- | --- |
| HD01 | Running nodes keep reaching each other |
| HD02 | A node that reboots comes back at its address and reaches the others, both families |
| HD03 | So do two nodes that reboot at the same time |
| HD04 | A new machine does not join (control: it joins once Headscale is back) |
| HD05 | Headscale starts again after the power cut, seconds after its first start, and every node is where it was |
| HD06 | After a reboot the traffic leaves the relay for the direct path |
| HD07 | HD02 again with Headscale stopped behind a web front that answers 503 |

`headscale-relays` (`services/headscale/tests/vm/relays.nix`), clauses D267
and D270:

| Id | Proves |
| --- | --- |
| HR01 | On chosen addresses the relay answers in both families, and a web server keeps the same port on another address |
| HR02 | The relay does not answer on the other address: no STUN, no DERP (control: its own addresses) |
| HR03 | A client that reaches it by IPv4 only and one by IPv6 only talk through it |
| HR04 | With one of two relays lost and Headscale up, clients move to the other |
| HR05 | With a relay and Headscale lost and a node rebooted, Headscale's return joins the nodes again |

`headscale-state` (`services/headscale/tests/vm/state.nix`), clause D265:

| Id | Proves |
| --- | --- |
| HS14 | clan-core's `borgbackup` takes the state with nothing set in this service |
| HS15 | On a disk that lost everything, the restore brings a machine back at its address, with no new key |
| HS16 | Only root reads the copy a backup is made from: it holds the server's private keys |

Not provable in VMs (field checks of the consumer): Let's Encrypt
issuance (`TLS-ALPN-01` and nginx's `HTTP-01` need the internet), NAT traversal, DERP across
real networks.

## 9. The clan network (D147)

Status: `built`; the exports are proven by nix-unit
(`test_clanNetworkExports`, `test_clanNetworkPeerNeedsADomain`). No
suite boots a deploy over the tailnet.

- Every instance exports `networking.priority = 2500` at instance scope,
  with clan-core's default module (`clan_lib.network.direct`: the kernel
  routes the tailnet, no proxy). 2500 is above clan-core's `internet`
  (2000) and `wireguard` (1000).
- Every client exports a `peer`: host `<machine>.<domain>` (its MagicDNS
  name), `clanNetwork.port`, `clanNetwork.user`. The domain is the
  server's `baseDomain`; a client-only instance has no server, so it
  exports a peer only when `clanNetwork.domain` names the domain.
- The clan CLI (`clan ssh`, `clan machines update`) walks the networks by
  priority and takes the first whose peer answers on SSH. It never gets
  that far for a machine with `inventory.machines.<m>.deploy.targetHost`:
  that address wins over every network. A consumer that wants the
  tailnet first leaves it unset and keeps the underlay address in
  `clan.core.networking.targetHost`, which the CLI tries last.
- The underlay stays the fallback (AGENTS.md rule 11): a deploy that
  breaks the tailnet is repaired over `targetHost`.
- The CLI reads `hosts`, `port` and `user` of a peer only. SSH options
  (a key file, a jump host) come from the operator's SSH configuration.
- The operator's machine must be on the tailnet and resolve MagicDNS
  names. Off the tailnet the peer does not answer and the next network
  or `targetHost` is used.

## 10. The state (D265)

- Every node's address is in the database, `/var/lib/headscale/db.sqlite`,
  and clients know the server by `noise_private.key`. Losing them means
  joining every machine again, at new addresses.
- The server declares both as `clan.core.state.headscale`. Before a
  backup a script copies them to `/var/lib/headscale-backup` (SQLite's
  own backup, so a running server is no problem), readable by root only; after a restore a
  script stops Headscale, puts them back and starts it.
- A power cut takes back nothing (D269): SQLite runs without its
  write-ahead log, so every write is on the disk before it counts, and the
  keys are synced after each start. Before, a cut seconds after the first
  start left an empty key and an empty database (found in the suite).
- With no backup provider in the clan nothing is copied. clan-core's
  `borgbackup` needs a client role on the machine and a destination.
- Clients need Tailscale 1.86 or newer.

## 11. Gaps

- Pre-auth keys are made by hand once per key lifetime (§4).
- An ephemeral node deleted while its machine keeps running (offline
  longer than `ephemeralTimeout`, then back) stays out until the next
  boot: the autoconnect runs at boot.
- The tray itself needs a graphical session; the suites prove its unit
  and the operator rule, not the icon.
- No OIDC: the keys are the only gate.
- Exit nodes and Tailscale SSH are not offered. Tags: the CI tag,
  client tags and restricted tags (D121, D126).

## 12. Relays (D267)

| Option | Default | Meaning |
| --- | --- | --- |
| `hostname` | (required) | The name clients dial, with a certificate for it |
| `region` | (required) | The relay's number, 900 to 998, one of its own per relay |
| `port` | `443` | TCP port (TLS) |
| `stunPort` | `3478` | STUN port (UDP) |
| `listen.ipv4`, `listen.ipv6` | `null` | The one address per family the relay listens on; both `null`: every address |
| `tls.mode` | `"letsencrypt"` | The relay's own ACME client (needs port 443), or `files` |
| `tls.certFile`, `tls.keyFile` | `null` | `files`: certificate and key paths |

- With a relay in the instance, Headscale's own (region 999) is off
  (§5): no client sits on a relay that goes down with Headscale.
- Losing a relay is no problem while Headscale runs: clients move to
  another one (HR04).
- With a relay **and** Headscale lost, a node that reboots can be cut off
  from its peers, also with a second relay up: a peer may have moved to
  that one, and nobody can tell the rebooted node. A short loss ends when
  the relay is back. After some two minutes the peer has closed its old
  connection to that relay, and only Headscale's return joins them again
  (HR05). So bring Headscale back first.
- **Chosen addresses (D270):** with `listen` the relay leaves the port on
  the machine's other addresses alone, a floating one for example. There
  is one `derper` per family, and the two forward to each other with a
  secret the machine makes itself. The relay map names the addresses, so
  clients ask no DNS. The DNS name must still point at them for Let's
  Encrypt *(two processes sharing one certificate: not tested)*.
- It is Tailscale's `derper` under a user of its own, with no login to the
  tailnet.
- It asks Headscale (`/verify`) before it lets a client in. While
  Headscale does not answer it lets everyone in: a relay is needed most
  then, and what it carries is encrypted end to end. A web front that
  answers 5xx in Headscale's place counts as no answer (D296): `derper`
  itself takes it as a no, so a small program on loopback asks for it.
- Not on the server's machine: that machine is the one it stands in for.

## 13. People and names (D301)

Status: `proven` by the VM suite `tailnet-people`.

People are Headscale users in groups, never tags: a tagged machine belongs
to nobody, and a key belongs to a user or to tags.

```nix
people = {
  super-admin = { users = ["ann"]; reach = ["*"]; };
  developer = { users = ["dan"]; reach = ["machines:22" "tag:watch-server:443"]; };
};
```

| `reach` | Means |
| --- | --- |
| `*` | Everything, the other people's devices too |
| `machines:<port>` | Every tagged machine of the instance |
| `tag:<name>:<port>` | The machines with that tag |

- With `people` the rule that lets the instance's users reach everything is
  gone. A client's own tags (`tags`) reach the tagged machines, no longer a
  person's device. Exported tags, CI and restricted tags are as before.
- Without `people` the policy is the same, byte for byte.
- So a client without a tag must say whose it is (`user`), or evaluation
  fails: it would reach nothing.
- A service adds what it offers a group: `network.people` of a cluster
  (`specs/kube.md` §11.1). The server exports the groups and their users
  (`tailnet.people`), so the service's own gate and the policy come from one
  setting.
- **The promises are tested while the system builds**, by Headscale's own
  checker (`headscale check policy` with `tests`): a person without `*`
  reaches nobody else's device, a tagged machine no person's device, a
  person with `*` all of them. A policy that breaks one does not build. The
  tests are no part of the served policy: there a user without a device
  would fail them.
- A person's own devices reach each other only as far as the groups say;
  Tailscale shows them to each other in any case.

**Names.** `names.<name> = [machines]` is `<name>.<baseDomain>` with the
addresses of one machine: the first of the list that is connected to
Headscale, and then the same one while it stays connected. One, because
MagicDNS answers with a single address of a name and Headscale keeps the
records in no order. A program beside Headscale looks every 10 s; with no
machine connected, and while Headscale starts, the last address stays.

- A machine counts only with a tag of the inventory: a device may call
  itself what it likes.
- A device that calls itself like one of the `names` may take the name from
  it. Use a name only where the other side proves itself: TLS, or an SSH host
  key.
- It follows the machine, not the service on it: an API server that is down
  on a machine that runs keeps the name.
