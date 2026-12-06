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
  Hardened (DP-B4): every key line is `restrict` with the forced command;
  public keys only (ed25519); post-quantum or x25519 key exchange and AEAD
  ciphers only; short login grace and three tries; a sandboxed unit
  (`ProtectSystem=strict`, `NoNewPrivileges`, ten capabilities, the
  `@system-service` syscalls). The config is
  `/etc/remote-builder/<instance>/sshd_config`.
- **client**: its own key pair, one `nix.buildMachines` entry per server and
  system class, `builders-use-substitutes`, and an ssh alias
  `<instance>-<server>` that carries the address, the port, the user and the
  pinned host key. The alias fails fast when the server is down
  (`ConnectTimeout 5`, a dead connection is dropped after about 45 s).
  It accepts only the pinned host key (`StrictHostKeyChecking yes`).
  Plain `ssh <server>` stays the machine's own.

## Trust

| `trust` | Meaning |
|---|---|
| `untrusted` (default) | The instance's user is no trusted Nix user. A client may build. It may upload only paths signed by a key the server trusts (its caches, itself). It cannot put a path of its choice into the server's store. The server signs what it builds |
| `trusted` | Every key of the instance may write any path into the server's store. It decides what every other user of that store receives. A server of a trusted instance serves no other instance (eval error) |

Which mode to pick:

- `untrusted` (the default) is for CI and for machines that never build
  locally. They set `nix.settings.max-jobs = 0`: every build runs on the
  server.
- An untrusted instance refuses every input a client built itself
  (contract limit L5): a `writeText`, the files of a VM suite, a docs
  build, anything built while the server was down. Nix does not fall
  back to a local build: the build fails ("lacks a signature by a
  trusted key"). A machine that builds locally and offloads cannot use
  an untrusted instance.
- `trusted` is for machines of one trust domain that build locally and
  offload, such as one owner's PCs. Every key of the instance is root
  on the server's store, so that server serves no other instance.

The machine may not undo `untrusted`: a `nix.settings.trusted-users`
with `*`, `rb-<instance>` or `@rb-<instance>`, or a sandbox other than
`true`, is an eval error.

The daemon admits an untrusted user only through
`nix.settings.allowed-users`. The service adds every instance user of
the machine to that list. A list option keeps only the values defined,
so a server that sets no list of its own would lose NixOS's default
`*`: that is an eval error. Set the list on the server: `["*"]` keeps
Nix open to every user, `["root" "@wheel"]` narrows it.

`authorizedKeys` takes `ssh-ed25519` and `sk-ssh-ed25519@openssh.com`
keys, one line each, without options: the service writes the options.

The port is `port`, or one derived from the instance name (22000 to
22999). `openFirewall` (default on) opens it.

## Resources

Every build of the server runs in `remote-builder.slice`:
`resources.cpuWeight` (default 20; a unit's default is 100) and
`resources.memoryMax` (default `80%`). A build that passes the limit is
killed; the daemon and the machine stay up. The bound is the daemon's:
it holds for the machine's own builds too. There is one slice per
machine: two instances on one server set the same `resources` (an eval
error names both otherwise).

`emulatedSystems` (default `aarch64-linux`, through binfmt) are offered
without `kvm` and `nixos-test`: an emulated build has no KVM.

## CI

`ciKey.enabled` is off by default. Turn it on for the server (best: an
instance of its own for CI, on a machine of its own):

```nix
roles.server.machines.builder.settings.ciKey.enabled = true;
```

`clan vars generate <server>` then makes the shared var `<instance>-ci`.
Its public half is authorized like a client key: the same `restrict`
line and the instance's trust (untrusted by default). The private half
is never deployed to a machine; only the clan's users can read it.

What the owner copies into the CI secrets (GitHub shown; the key goes
from `clan` into `gh` and is never printed):

```sh
# the private key
clan vars get <server> <instance>-ci/id_ed25519 \
  | gh secret set REMOTE_BUILDER_KEY -R <owner>/<repo>
# the pinned host key of the instance's sshd (public)
clan vars get <server> <instance>-host-key/ssh_host_ed25519_key.pub \
  | gh secret set REMOTE_BUILDER_HOST_KEY -R <owner>/<repo>
# address and port: read them from a client's alias
ssh -G <instance>-<server> | awk '$1 == "hostname" {print $2}' \
  | gh secret set REMOTE_BUILDER_HOST -R <owner>/<repo>
ssh -G <instance>-<server> | awk '$1 == "port" {print $2}' \
  | gh secret set REMOTE_BUILDER_PORT -R <owner>/<repo>
```

The runner's nix-daemon opens the connection as root, so the key and the
ssh config go to root. The user is `rb-<instance>`:

```yaml
- name: Remote builder
  env:
    KEY: ${{ secrets.REMOTE_BUILDER_KEY }}
    HOST_KEY: ${{ secrets.REMOTE_BUILDER_HOST_KEY }}
    HOST: ${{ secrets.REMOTE_BUILDER_HOST }}
    PORT: ${{ secrets.REMOTE_BUILDER_PORT }}
  run: |
    sudo install -d -m 0700 /root/.ssh
    printf '%s\n' "$KEY" | sudo install -m 0600 /dev/stdin /root/.ssh/remote-builder
    printf 'remote-builder %s\n' "$HOST_KEY" | sudo tee /root/.ssh/known_hosts > /dev/null
    printf 'Host remote-builder\n  HostName %s\n  Port %s\n  User rb-<instance>\n  IdentityFile /root/.ssh/remote-builder\n  IdentitiesOnly yes\n  HostKeyAlias remote-builder\n  StrictHostKeyChecking yes\n' \
      "$HOST" "$PORT" | sudo tee /root/.ssh/config > /dev/null
    sudo nix store info --store ssh-ng://remote-builder
- run: >
    nix build --max-jobs 0 --builders-use-substitutes
    --builders 'ssh-ng://remote-builder x86_64-linux - 16 10 benchmark,big-parallel,kvm,nixos-test'
    .#<attr>
```

`--builders` needs the runner's user in the runner's `trusted-users`
(the usual Nix installer actions set it). `--max-jobs 0`: on an
untrusted instance an input CI built itself is refused, so everything
is built on the server. The runner's OpenSSH needs `sntrup761x25519`
or `curve25519` key exchange (OpenSSH 6.5 and later).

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

Proven by the VM suite `remote-builder` (DP-B1 to DP-B4): a forged path
is refused, two instances run beside the machine sshd, the instance sshd
offers publickey only and refuses legacy algorithms, a build that eats
memory is killed alone. Contract: `specs/remote-builder.md`.
