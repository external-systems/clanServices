# odoo: the current contract

The contract of the `odoo` service (`services/odoo/default.nix`, D316).
Status words: `planned`, `built`, `proven` (`specs/decisions.md` §1).

## 1. Model

- [Odoo](https://www.odoo.com) Community, from the packages `odoo19` and
  `odoo20` of external-systems/pkgs.
- One clan instance is one Odoo: one server, one PostgreSQL database, one
  hostname. Any number of instances, on any machines, several on one.
- One role, `server`, one machine per instance.
- An `ingress` instance (`specs/ingress.md`) holds the hostname, the
  certificate and CrowdSec. Odoo has no TLS and no proxy of its own.
- The entry is this machine, or another one over the clan's tailnet.
- Everything on the machine is named `odoo-<instance>`: the unit, the
  user, the PostgreSQL role and database, the clan var, the state.
- The NixOS module `hostSpec.services.odoo` of external-systems/modules
  stays as it is: throwaway instances on a developer's machine, with
  reset copies, snapshots and a mail catcher. This service has none of
  the three.

## 2. Options

| Option | Default | Meaning |
| --- | --- | --- |
| `hostname` | (required) | The site's name; links in mails and reports begin with it |
| `ingress.instance`, `ingress.tag` | `null` | Which instance fronts it; exactly one of the two |
| `ingress.network` | `null` | The network an entry on another machine comes over |
| `middlewares` | `[]` | Middlewares of the `ingress` instance in front of the whole site |
| `uploadSeconds` | `null` | How long one upload may take; the instance's `limits.timeouts.read` must allow it |
| `version` | `"20"` | The series, `"19"` or `"20"` |
| `port` | `8069` | HTTP; the websocket process has the port above. Each instance of a machine needs two of its own |
| `modules` | `[]` | Apps to install, at the first start or later |
| `demoData`, `language` | `false`, `null` | At the creation of the database only |
| `neutralize` | `false` | For tests: mail servers, payments and scheduled actions off |
| `workers`, `memoryMax`, `limits.*` | 2, `4G`, ... | HTTP processes; the cap of the instance; the caps of a worker |

## 3. The network

| The entry is | Odoo listens on | Who reaches the two ports |
| --- | --- | --- |
| this machine | loopback | this machine |
| another machine of the tailnet | every address | the entry machine, by its tag (`specs/ingress.md` §7.3, D315) |

- Odoo believes forwarded headers from everyone who reaches it
  (`proxy_mode`). So nobody but the entry machine may: a forged address
  would get around Odoo's own login limit and its log.
- The site is two endpoints: `/`, and `/websocket` on the other port.

## 4. Logins

- Odoo answers a wrong password at the form with status 200 and the page,
  and a right one with a redirect. The hub's rules count 401 and 403 and
  see nothing. The endpoint says so with `failedLogin`, and CrowdSec bans
  who keeps failing (`specs/ingress.md` §9.3).
- A program signs in at `/web/session/authenticate`, `/jsonrpc` and
  `/xmlrpc`, which answer 200 to both. CrowdSec cannot tell them apart.
  There only Odoo's own limit holds, and it is a weak one: each worker
  counts for itself, in memory. An address has ten guesses per worker, and
  then one a minute per worker (20, then 2 a minute, with `workers = 2`).
  Enough for the generated password, not for a weak one of a user: give
  users strong passwords or a second factor. With `middlewares` the whole site, these
  paths too, is behind a login or an address list.
- The database manager is off (`list_db`), and its master password is a
  new random one at each start that nobody knows.

One clan var, `odoo-<instance>`:

| File | Deployed | Meaning |
| --- | --- | --- |
| `admin-hash` | yes | What the user `admin` gets, as Odoo stores it (PBKDF2-SHA512, 600,000 rounds) |
| `admin-password` | no | For people: `clan vars get` |

It is set when the var is new or changed. A password changed in Odoo
stays through restarts and deploys.

## 5. The life of a database

- **A start** compares the database with the configuration, and creates
  it, updates every module (another build of Odoo), or installs `modules`
  added later. Each step's marker is written last: a start that was cut
  off does the step again.
- **Another series is refused.** Odoo's own upgrade between series is a
  paid service. With `version` changed the unit fails, says why, and
  changes nothing.
- **Backup:** the dump and the files are one `clan.core.state`,
  `odoo-<instance>`, so the clan's backup services take both. The service
  configures no backup itself.
- **`odoo-<instance>-reset --yes`** starts over.
- Removing the instance from the inventory leaves its database and its
  files on the machine.

## 6. Metrics

On a `target` of `monitoring` a timer writes
`/run/clan-metrics/odoo-<instance>.prom` every 30 s, and the node
exporter that is there anyway serves it: no port opens. Label `odoo`: the
instance.

`clan_odoo_up` (Odoo and its database answer), `clan_odoo_info`,
`clan_odoo_health_seconds`, `clan_odoo_database_bytes`,
`clan_odoo_files_bytes`, `clan_odoo_users`, `clan_odoo_failing_jobs`,
`clan_odoo_memory_bytes`, `clan_odoo_restarts_total`,
`clan_odoo_probe_timestamp_seconds`.

Alerts, in `monitoring`'s `defaultRules`: `OdooDown` (10 min; the first
start of a database takes minutes) and `OdooProbeStale`.

## 7. Suites

`odoo` (`services/odoo/tests/vm/default.nix`): Headscale, the entry
machine with CrowdSec, two instances (20 and 19) on a third, the
monitoring server, a person's device, and the internet.

| Id | Proves |
| --- | --- |
| OD01, OD02 | Both sites answer with HTTPS; the admin's password is not on the machine |
| OD03 to OD05 | The ports are closed to a person's device that the policy lets through, to a machine with another role, and to the underlay, over both families (control: the entry machine) |
| OD06 to OD09 | Each instance has its own password and records; the websocket opens through the entry |
| OD10 | Odoo records the client's address, not a forged one |
| OD11 | Nobody downloads a database |
| OD12 to OD15 | The metrics reach Prometheus; a stopped instance is down and its alert is pending |
| OD16 to OD18 | Password guesses at the form are a ban from every site; four wrong ones and many right ones are not |
| OD19 | Of 40 guesses over RPC Odoo checks a few and ignores the rest |
| OD20 | A scan is a ban |
| OD21, OD22 | The ports stay closed through a reload, a restart of the firewall and a reboot, and the data stays |

`odoo-single` (`services/odoo/tests/vm/single.nix`): the entry and both
series on one machine.

| Id | Proves |
| --- | --- |
| OS01, OS02 | Both sites; the ports are on loopback |
| OS03 | One instance's user reads nothing of the other |
| OS04, OS05 | Links begin with the site's name; `neutralize` is per instance |
| OS06 | A password changed in Odoo stays |
| OS07, OS08 | The clan's backup hooks save and restore an instance |
| OS09 | A killed server comes back |
| OS10, OS15 | An app added later, and another build: the data stays |
| OS11, OS12 | A database of another series is refused, untouched; the other instance goes on |
| OS13, OS14 | A reset, of one instance only |

## 8. Known gaps

- Nobody is banned for guesses over RPC (§4).
- No extra addons: only what Odoo ships.
- Mail is set up in Odoo, not here.
- PostgreSQL is the machine's, shared by its instances, and not tuned.
- A new tag reaches a machine that is in the tailnet already only when the
  operator sets it (`specs/ingress.md` §7.3): adding the first instance
  behind an entry on another machine needs that step once.
- An update of every module runs at the start of the unit: the site is
  away meanwhile.
- Not proven: an IPv6-only client, a database of production size.
