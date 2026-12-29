# attic: the current contract

The contract of the `attic` service, as built in
`services/attic/default.nix`. Decisions D122 (the cache) and D121 (the
CI tag of the `headscale` service, `specs/headscale.md` §5). Status
words: `planned`, `built`, `proven` (`specs/decisions.md` §1).

## 1. Model

- A Nix binary cache ([attic](https://github.com/zhaofengli/attic)) for
  the fleet. Since 2026-12-21 GitHub Actions runs no check and uses no
  cache (external-systems/pkgs `documentation/docs/ci.md`): the `dev`
  cache carries the local checks, and the `ci-*` tokens and the
  `public`/`private` caches have no CI writer any more.
- Two roles: `server` (atticd, at most one per instance and one per
  machine) and `client` (nix pulls from the caches; one per machine,
  because nix has one netrc file).
- The tailnet is the network: the server's port opens on `tailscale0`
  only. The server is a client of the `headscale` instance, tagged
  `tag:cache`; CI runners join with an ephemeral key tagged `tag:ci`,
  which reaches `tag:cache:8080` and nothing else (D121).
- Two caches by default: `public` (builds of public repositories, no
  token to pull) and `private` (builds of private ones, a token to
  pull).

Status of the whole file: `proven` by the VM suite `attic` (`ATTIC_OK`)
and nix-unit, where §8 names a proof; `built` elsewhere.

## 2. Options

`server`:

| Option | Default | Meaning |
| --- | --- | --- |
| `url` | (required) | The URL clients and CI reach the server at: its MagicDNS name and port, no trailing slash |
| `port` | `8080` | atticd's port (the headscale CI tag reaches 8080 by default) |
| `interface` | `"tailscale0"` | The only link the port opens on |
| `retention` | `"30 days"` | An object nobody pushed or pulled for this long is collected |
| `caches` | `public` (public), `private` | Per cache: `public`, `priority` (41), `upstreamKeyNames` (`cache.nixos.org-1`), `everyClient` (`true`; `false` for a `dev` cache, D127) |
| `tokens` | `ci-public`, `ci-private`, `pull-private` | Per token: `pull`, `push` (cache patterns), `validity` (`1y`) |

`client`:

| Option | Default | Meaning |
| --- | --- | --- |
| `caches` | `null` (every cache of the server) | The caches to pull from |
| `tokenFile` | `null` (the shared clan var) | A file holding the pull token for the private caches |
| `push` | `null` | A cache this machine pushes every new store path to (`attic watch-store`, D127); never one with `everyClient` (asserted) |
| `pushTokenFile` | `null` (on the server a token it mints; elsewhere the shared var `attic-<instance>-push`) | A token that pushes to `push` and pulls the private caches; it replaces `tokenFile` |

A client with `caches = null` pulls every cache with `everyClient`,
plus its `push` cache.

## 3. Network

- atticd listens on `[::]:port`; the NixOS firewall opens the port on
  `interface` only. Off the tailnet the port is closed (AT05).
- Plain HTTP: WireGuard already encrypts the tailnet, and Headscale
  offers no certificates for tailnet names.
- A client off the tailnet loses the cache and builds instead:
  `fallback = true`, `connect-timeout = 5` (both `mkDefault`).

## 4. Keys and tokens

All clan vars; nothing secret enters the Nix store.

| Generator | Machine | Files |
| --- | --- | --- |
| `attic-<instance>-server` | server | `env` (atticd's `ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64`), `rs256` (not deployed) |
| `attic-<instance>-<cache>-key` | server | `key` (the signing key), `key.pub` (public) |
| `attic-<instance>-tokens` | server, never deployed | One file per `tokens` entry, minted with `atticadm make-token` from `rs256` |
| `attic-<instance>-pull` | clients, shared, prompted | `token`: the pull token for the private caches |
| `attic-<instance>-push` | pushing clients off the server, shared, prompted | `token`: pushes to `push`, pulls the private caches (D127) |
| `attic-<instance>-self-token` | the server's own pushing client | `token`: minted from `rs256`, exactly its caches and its `push` |

- Signing keys are vars, not attic state: `attic-<instance>-caches`
  (a oneshot after atticd) creates each declared cache with its var's
  key, and sets the key and settings again at every start (attic's API
  takes a client keypair, `KeypairConfig::Keypair`). A client pins the
  keys at evaluation (`clanLib.getPublicValue`), so a lost database
  never changes a key (AT08). A failed run (uploads at boot can hold the
  SQLite database locked) is retried every 10 s, at most 20 times in
  30 min; then the unit is `failed` (AT15).
- Tokens: `ci-public` (pull and push `public`), `ci-private` (pull both,
  push `private`), `pull-private` (pull both). The owner reads them with
  `clan vars get` and hands them out: CI (external-systems/pkgs
  `ci.md`) and the clients' shared var. A change of `tokens` regenerates
  them (the generator's `validation`).
- A pull token cannot push (AT06); the private cache refuses a pull
  without a token (AT07).

## 5. Garbage collection and statistics

`attic-<instance>-statistics` runs `ANALYZE` on the database once a day
(D276). To run it now: `systemctl start attic-<instance>-statistics`, and
`systemctl restart atticd` to use the result at once.


- atticd's collector runs every 12 hours and deletes objects not pushed
  or pulled within `retention`.
- Paths signed by `upstreamKeyNames` (cache.nixos.org) are never pushed:
  the cache holds only what the org built.

## 6. The dev cache (D127)

- A cache with `everyClient = false` (`dev`): the clients that set
  `push = "dev"` run `attic-<instance>-watch-store`, which pushes every
  new store path as it appears: what the machine builds, and on a
  remote builder what it builds for the others. The token goes into the
  attic client's config file in a runtime directory, never on a
  command line. It first waits up to 2 min for the server (a first join
  or a boot: the tailnet name does not resolve yet), then restarts every
  30 s while the server is away.
- What dev machines build stays among dev machines. A trusted remote
  builder takes any path a client hands it, so the dev cache is as
  trusted as the least trusted dev machine: no CI token pulls it
  (AT13), and CI never substitutes from it. The flow is one way: dev
  machines read what CI pushed, CI never reads what they pushed.
- `upstreamKeyNames` of `dev` should name cache.nixos.org's key and the
  instance's other caches (`<instance>-public-1`, `<instance>-private-1`):
  a path a dev machine pulled from them is not pushed again (AT14).
- The server's own client mints its token from the server's secret
  (`attic-<instance>-self-token`), so it needs no prompt (AT11).

## 7. Out of scope

- Public (internet) exposure: never. CI reaches the cache only through
  the tailnet.
- Pushing into a cache CI reads: never from the fleet. CI's
  merge-queue runs alone push `public` and `private`. A dev machine
  pushes only to a cache that no CI token pulls (D127).
- S3 storage: local disk on the server. A move to S3 is a new cache and
  a re-push.

## 8. Suites

`attic` (`services/attic/tests/vm/default.nix`), clauses D121 and D122:

| Id | Proves |
| --- | --- |
| AT01 | The server joins its own tailnet with the key it made, tagged `tag:cache` (D121) |
| AT02 | A CI node reaches the cache over the tailnet (D121) |
| AT03 | A CI node does not reach another port of the cache node (control: a user's node does; D121) |
| AT04 | A CI node does not reach a user's node (control: the tagged cache node does; D121) |
| AT05 | The cache port is closed off the tailnet (control: the same client over the tailnet) |
| AT06 | A pull-only token cannot push (control: the CI token pushes) |
| AT07 | The private cache refuses a pull without a token (control: the pull token) |
| AT08 | attic signs with the key from the clan var |
| AT09 | A client substitutes what CI pushed and trusts its key |
| AT10 | An ephemeral CI node is gone after logout (D121) |
| AT11 | The server's own build reaches the dev cache by itself, with the token it minted (D127) |
| AT12 | A PC's build reaches the dev cache and another dev machine substitutes it (D127) |
| AT13 | A CI token cannot pull the dev cache (control: the dev token reads it; D127) |
| AT14 | A path signed by the public cache is not pushed to dev (control: the PC's own build is there; D127) |
| AT15 | The caches unit retries while attic's database is locked, and recovers by itself (D122) |
| AT16 | With statistics a chunk is found by its hash, and atticd still serves (control: without them SQLite picks the index by state; D276) |

Not provable in VMs: GitHub Actions itself (the runner, the
`cache-push` environment); that is external-systems/pkgs CI.

## 9. Gaps

- Tokens expire after `validity` (one year): regenerate and hand out
  again.
- One server: the cache is down while it is.
- watch-store pushes everything new, also short-lived build inputs;
  `retention` collects what nobody pulls.
