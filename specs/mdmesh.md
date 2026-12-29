# mdmesh: the current contract

The contract of the `mdmesh` service (`services/mdmesh/default.nix`,
D212). Status words: `planned`, `built`, `proven`
(`specs/decisions.md` §1).

## 1. Model

- [MDMesh](https://github.com/MDMesh-app/MDMesh), an Android device
  manager, for tests and demos. No backups: the data is disposable.
- It replaces the NixOS module `hostSpec.services.mdmesh` of
  external-systems/modules, which had its own nginx. No machine ran it.
- One role, `server`: upstream's signed images in upstream's "behind
  your own proxy" mode, four containers on one network. An `ingress`
  instance (`specs/ingress.md` §7.6) holds the hostname and the
  certificate.
- One instance per machine: upstream's edge expects fixed names.
- The containers' bridge, `mdmesh0`, is claimed in the ownership registry
  (`specs/netif.md` N6): netif never removes it.
- Off on purpose: the one-click updates (they need the container
  engine's socket), Cloudflare Tunnel, SMTP.

## 2. Options

| Option | Default | Meaning |
| --- | --- | --- |
| `hostname` | (required) | The console's and the device API's name; enrolled devices keep it |
| `ingress.instance`, `ingress.tag` | `null` | Which instance fronts it; exactly one of the two |
| `console.middlewares` | `[]` | Middlewares of the instance in front of the console, its sign-in and the admin API; the devices' paths pass none (D261) |
| `port` | `8090` | The published port of MDMesh's edge |
| `uploadSeconds` | `1800` | How long one upload may take; the instance's `limits.timeouts.read` must allow it |
| `apks.directory` | `null` | A directory served at `/apks/`, with no listing |
| `apks.port` | `8091` | The port of its file server |
| `version`, `images` | 0.6.5 | The release, by digest. The seed's SQL is pinned in the service |
| `javaOptions` | `""` | Extra JVM options |

## 3. The entry

| The entry is | The ports | MDMesh's edge believes |
| --- | --- | --- |
| this machine | on loopback | this machine (`host`) |
| other machines | on every IPv4 address; the service drops every sender but the entry machines (D218) | their addresses on the network both are in (D223) |

- Both at once is an evaluation error: upstream's edge takes `host` with
  a loopback port only.
- With `console.middlewares` the site is several endpoints of one port
  (D261): `/rest/public/agent/`, `/agent/ws/`, `/files/` and
  `/update/agent.apk` have no middleware, everything else has them. The
  open paths are a list, so a path nobody thought of is closed. They are
  what the agent of the pinned release calls: read them again at an
  update.
- `/apks/` is a second endpoint of the same hostname, with a file server
  of its own: Traefik serves no files.

## 4. Secrets

One clan var, `mdmesh-<instance>`:

| File | Deployed | Meaning |
| --- | --- | --- |
| `environment` | yes | The database password and the server's hash secret |
| `admin-hash` | yes | The hash the seed gives the user `admin` |
| `admin-password` | no | For people: `clan vars get`. MDMesh asks for a new one at the first login |

- The seed runs once, on a new database. A new var changes nothing in a
  seeded one; the database password must then be kept.
- MDMesh stores passwords as salted SHA-1 of an MD5. That is upstream's
  choice; the generated password has 96 bits.

## 5. Suite

`mdmesh` (`services/mdmesh/tests/vm/default.nix`), clause D212, the
entry on another machine, with podman:

| Id | Proves |
| --- | --- |
| MD01 | The four containers run, the database is seeded once |
| MD02 | The password is not on the machine |
| MD03 | The console through the entry; the edge believes it that the request was HTTPS |
| MD04 | Both ports are closed to other machines (control: the entry machine) |
| MD05 | The clan var's password logs in, a wrong one does not |
| MD06 | The server records the client's address, not a forged one |
| MD07, MD08 | `/apks/`: the file and its type; no listing, nothing outside the directory |
| MD09 | An upload that takes longer than Traefik's default 60 s |
| MD10 | A device's wake socket, quiet for over a minute, still delivers |
| MD11, MD12 | A restart keeps the data; `mdmesh-reset` starts over |
| MD14 | The console, its sign-in and the admin API answer 403 to an address not listed, with a valid session too (control: the listed one) |
| MD15 | No spelling of a path (`..`, `%2e`, `%2f`, `;`) leads from an open path to a closed one, and no forwarded header claims an address |
| MD16 to MD19 | A phone at such an address enrolls, checks in, downloads a hosted file, and opens its wake socket |
| MD13 | A netif apply keeps the containers' bridge (control: without the claim it would go) |

Not proven: docker as the container backend, a real device, a socket
quiet for an hour.
