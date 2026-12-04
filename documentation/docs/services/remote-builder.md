# remote-builder

A fleet utility, outside the Kubernetes contracts (D65): nix builds offloaded
to a build machine over `ssh-ng`, nixbuild.net style. The service code, its
eval tests and its VM suite live in `services/remote-builder/`.

Remote nix builds in the style of [nixbuild.net](https://docs.nixbuild.net/getting-started/),
on machines of a clan. Every name carries the instance, shown here for an
instance called `remote-builder`.

```nix
inventory.instances.remote-builder = {
  module = {
    input = "clanServices";
    name = "remote-builder";
  };
  roles = {
    server.machines.builder.settings.address = "builder.example.com";
    client.tags.pc = {};
  };
};
```

## What each role gets

- **server**: the instance's **own sshd** (`remote-builder-<instance>-sshd`):
  own port, own host key (a clan var), own user `rb-<instance>`, forced
  `nix-daemon --stdio`, no shell, no terminal, no forwarding. The machine's
  sshd and its host keys are not touched. Two instances work on one server.
- **client**: its own key pair, one `nix.buildMachines` entry per server and
  system class, `builders-use-substitutes`, and an ssh alias
  `<instance>-<server>` that carries the address, the port, the user and the
  pinned host key. The alias fails fast when the server is down
  (`ConnectTimeout 5`, a dead connection is dropped after about 45 s).
  Plain `ssh <server>` stays the machine's own.

## Trust

| `trust` | Meaning |
|---|---|
| `untrusted` (default) | The instance's user is no trusted Nix user. A client may build. It may upload only paths signed by a key the server trusts (its caches, itself). It cannot put a path of its choice into the server's store. The server signs what it builds |
| `trusted` | Every key of the instance may write any path into the server's store. It decides what every other user of that store receives. A server of a trusted instance serves no other instance (eval error) |

What untrusted costs: an input the client built on its own (a
`writeText`, a build made while the server was down) is refused. Set
`nix.settings.max-jobs = 0` on such a client: then everything is built
on the server.

The port is `port`, or one derived from the instance name (22000 to
22999). `openFirewall` (default on) opens it.

## Resources

Every build of the server runs in `remote-builder.slice`:
`resources.cpuWeight` (default 20; a unit's default is 100) and
`resources.memoryMax` (default `80%`). A build that passes the limit is
killed; the daemon and the machine stay up. The bound is the daemon's:
it holds for the machine's own builds too.

`emulatedSystems` (default `aarch64-linux`, through binfmt) are offered
without `kvm` and `nixos-test`: an emulated build has no KVM.

## CI

`ciKey.enabled` is off by default. Give CI an instance of its own (best:
a machine of its own) and turn it on there. The private half is never
deployed:

```sh
clan vars get <server> <instance>-ci/id_ed25519
```

The runner needs the alias's settings: host, port, user `rb-<instance>`
and the host key (`clan vars get <server> <instance>-host-key/ssh_host_ed25519_key.pub`).

## Order of operations

Server and clients read each other's public vars, so generate before
deploying:

```sh
clan vars generate <server> <client>...   # keys, host key, signing key
clan machines update <server>             # authorizes the client keys
clan machines update <client>...          # buildMachines + known_hosts
```

A client added later needs `clan vars generate <client>` and a server
redeploy before its builds are accepted.

## Try it

On a client:

```sh
sudo nix store info --store ssh-ng://<instance>-<server>   # as root, like nix-daemon
nix build --max-jobs 0 --rebuild nixpkgs#hello             # local jobs off: must build remotely
```

## Status

Proven by the VM suite `remote-builder` (DP-B1 to DP-B3): a forged path
is refused, two instances run beside the machine sshd, a build that eats
memory is killed alone. Contract: `specs/remote-builder.md`.
