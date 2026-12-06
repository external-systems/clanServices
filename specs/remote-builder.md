# remote-builder: the current contract

The contract of the `remote-builder` service, as built in
`services/remote-builder/default.nix`. Decision D65 (`specs/decisions.md`);
clauses DP-B1 to DP-B4 of `specs/data-plane-contract.md`.
Status words: `planned`, `built`, `proven` (`specs/decisions.md` §1).

## 1. Model

- A fleet utility: remote Nix builds over `ssh-ng`, in the style of
  nixbuild.net.
- It is outside the two cluster contracts. It touches no network
  renderer, no FRR, no Cilium and no cluster object.
- Two roles: `server` (builds) and `client` (sends builds to every
  server of the instance).
- A machine may hold both roles in different instances.
- Consumer today: external-systems/home.
- No old behaviour is kept (owner, P6): no `trusted` default, no CI key
  by default, no alias for the old host key, no `nix.sshServe`.

Status of the whole file: `proven` by the VM suite `remote-builder`
and nix-unit (`services/remote-builder/tests/`), where §7 names a proof.

## 2. Options

Only the `server` role has options. The `client` role has none.

| Option | Default | Meaning |
| --- | --- | --- |
| `address` | `null` (the machine name) | Address or DNS name clients connect to |
| `port` | `null` (derived from the instance name, 22000 to 22999) | TCP port of the instance's sshd |
| `openFirewall` | `true` | Open that port |
| `trust` | `"untrusted"` | `untrusted` or `trusted` (§5) |
| `systems` | `["x86_64-linux"]` | Systems built natively |
| `emulatedSystems` | `["aarch64-linux"]` | Systems built under binfmt (qemu-user); offered without `kvm` and `nixos-test` |
| `maxJobs` | `16` | Builds one client may run at once |
| `speedFactor` | `10` | Preference; the local machine counts 1 |
| `supportedFeatures` | `["benchmark" "big-parallel" "kvm" "nixos-test"]` | Features advertised for the native systems |
| `resources.cpuWeight` | `20` | CPU weight of the build slice; the same on every instance of one machine (§3) |
| `resources.memoryMax` | `"80%"` | Memory limit of the build slice; the same on every instance of one machine (§3) |
| `ciKey.enabled` | `false` | Generate and authorize a CI key (§5) |
| `authorizedKeys` | `[]` | Extra public keys not managed by clan: `ssh-ed25519` or `sk-ssh-ed25519@openssh.com`, one line, no options (type check) |

## 3. What a server gets

- **An own sshd per instance** (DP-B2): unit
  `remote-builder-<instance>-sshd`, its own port, its own host key (a
  clan var), `AllowUsers rb-<instance>`, public keys only, `UsePAM no`,
  `ForceCommand nix-daemon --stdio`, no terminal, no forwarding. Its
  config is `/etc/remote-builder/<instance>/sshd_config`, the authorized
  keys `/etc/remote-builder/<instance>/authorized_keys`.
- **The store protocol and nothing else** (DP-B4):
  - every key line is `restrict,command="<nix>/bin/nix-daemon --stdio" <key>`
    (client keys, the CI key and `authorizedKeys` alike), so the line
    holds even without `ForceCommand`;
  - `AuthenticationMethods publickey`; password, keyboard-interactive
    and host-based logins are off; `PermitUserEnvironment no`,
    `DisableForwarding yes` beside the single forwarding switches,
    `PermitListen none`, `PermitOpen none`;
  - algorithms: key exchange `mlkem768x25519-sha256`,
    `sntrup761x25519-sha512` (both names), `curve25519-sha256` (both
    names); ciphers `chacha20-poly1305`, `aes256-gcm`, `aes128-gcm`; MACs
    the `-etm` SHA-2 and UMAC-128 ones; host key and user keys ed25519
    (`sk-ssh-ed25519` too for user keys);
  - `LoginGraceTime 20`, `MaxAuthTries 3`, `ClientAliveInterval 30`,
    `ClientAliveCountMax 4` (a dead client frees its slot after two
    minutes); `MaxStartups` and `PerSourcePenalties` keep sshd's
    defaults; `LogLevel VERBOSE` logs each key's fingerprint.
- **A sandboxed unit** (DP-B4): `NoNewPrivileges`, `ProtectSystem=strict`
  (only the daemon socket directory writable), `ProtectHome`,
  `PrivateTmp`, `PrivateDevices`, `ProtectProc=invisible`, the kernel,
  clock, hostname and cgroup protections, `RestrictNamespaces`,
  `RestrictSUIDSGID`, `RestrictRealtime`, `LockPersonality`,
  `RestrictAddressFamilies` `AF_UNIX AF_INET AF_INET6`,
  `SystemCallFilter` `@system-service chroot` (`EPERM` for the rest),
  `UMask 0077`, and a bounding set of ten capabilities (`AUDIT_WRITE`,
  `CHOWN`, `DAC_OVERRIDE`, `DAC_READ_SEARCH`, `FOWNER`, `KILL`,
  `NET_BIND_SERVICE`, `SETGID`, `SETUID`, `SYS_CHROOT`): no
  `SYS_ADMIN`, `SYS_PTRACE`, `NET_ADMIN`, `BPF` or `SYS_MODULE`. Builds
  run in `nix-daemon.service`, so the sandbox costs them nothing.
- The machine's own sshd, `services.openssh` and the machine's host
  keys are not touched. A machine without an sshd of its own gets the
  `sshd` privilege separation user.
- User `rb-<instance>`: a system user with the password field `*` (no
  password; not a locked account, which sshd without PAM refuses).
- **Trust** (DP-B1, §5). `untrusted`: the user is not in
  `trusted-users`. `trusted`: it is.
- **A signing key** (a clan var): `secret-key-files` and the public
  half in `trusted-public-keys`. A path the server built for one client
  is accepted again when another client uploads it.
- **A slice** (DP-B3): `nix-daemon.service` runs in
  `remote-builder.slice` with `CPUWeight`, `MemoryMax`,
  `MemorySwapMax = 0`; `OOMPolicy = continue` on the daemon. The bound
  is per daemon: it also covers the machine's own builds. A bound per
  instance would need a daemon per instance (not built). The slice is
  rendered once per machine (`perMachine`), at `mkDefault`. The
  instances of one machine must set the same `resources`: different
  values are an eval assertion that names each instance's values, never
  a module merge conflict.
- `nix.settings`: `system-features` from the option,
  `builders-use-substitutes`; `max-jobs = auto`, `cores = 0`,
  `min-free` 20 GiB, `max-free` 100 GiB at a priority between
  clan-core's defaults and the machine's own settings.
- Garbage collection weekly, older than 14 days (`mkDefault`).
- `boot.binfmt.emulatedSystems` from `emulatedSystems`.

## 4. What a client gets

- Its own key pair from a clan var, read by root's nix-daemon.
- `nix.distributedBuilds = true`, `builders-use-substitutes`.
- Per server two `nix.buildMachines` entries: the native systems with
  every feature, the emulated systems without `kvm` and `nixos-test`.
  Protocol `ssh-ng`, user `rb-<instance>`, host name the alias.
- One ssh `Host` block per server, named `<instance>-<server>`: the
  real address, the port, the user, the key, `HostKeyAlias`,
  `StrictHostKeyChecking yes`, `UpdateHostKeys no` (only the pinned
  instance key; nothing is learned),
  `ConnectTimeout 5`, `ConnectionAttempts 1`, `ServerAliveInterval 15`,
  `ServerAliveCountMax 3`. A dead builder fails fast and nix falls
  back. Plain `ssh <server>` is not shadowed.
- A known-hosts entry `<instance>-<server>` with the server's pinned
  instance host key, once that key exists.

## 5. Vars and trust

| Generator | Scope | Files |
| --- | --- | --- |
| `<instance>-host-key` | per server | `ssh_host_ed25519_key` (secret), `.pub` (public) |
| `<instance>-signing-key` | per server | `key` (secret), `key.pub` (public) |
| `<instance>-client` | per client | `id_ed25519` (secret, deployed), `.pub` (public) |
| `<instance>-ci` | shared, only with `ciKey.enabled` | `id_ed25519` (secret, `deploy = false`), `.pub` (public) |

- The CI key is one more key of the instance. Its public half is
  authorized on every server of the instance that sets `ciKey.enabled`,
  with the same `restrict` line as a client key and the instance's
  trust: on an untrusted instance CI is untrusted too.
- The CI private key is never deployed to a machine (`deploy = false`):
  only the clan's users can decrypt it. The operator hands it to CI
  without printing it (`README.md`, "CI"):
  `clan vars get <server> <instance>-ci/id_ed25519 | gh secret set ...`.
- CI connects like a client: the server's address, the port, user
  `rb-<instance>`, the pinned host key
  (`<instance>-host-key/ssh_host_ed25519_key.pub`), and
  `--max-jobs 0` on an untrusted instance.
- A client without a generated key is skipped on the server. A server
  without a generated host key gets no known-hosts entry on clients.

Trust:

- A trust domain is a machine: instances on one server share one store
  and one daemon.
- `untrusted` (default): a client cannot add a path the server does
  not trust, so it cannot change what another client receives.
- Cost (contract L5): an untrusted instance refuses every input a
  client built itself (a `writeText`, the files of a VM suite, a docs
  build, a build made while the server was down). Nix does not fall
  back to a local build: the offload fails ("lacks a signature by a
  trusted key").
- Who picks `untrusted`: CI and machines that never build locally,
  with `nix.settings.max-jobs = 0`, so every build runs on the server.
- Who picks `trusted`: machines of one trust domain that build locally
  and offload (one owner's PCs). Every key of the instance is root on
  the server's store. A server of a trusted instance serves no other
  instance (eval assertion).
- The default stays `untrusted`: a new instance protects the server's
  store until its owner names the trust domain.
- A client's signing key is never put into the server's trusted keys:
  signing is trust.
- An untrusted instance stays untrusted: the machine's
  `nix.settings.trusted-users` may not hold `*`, `rb-<instance>` or
  `@rb-<instance>` (eval assertion).
- The daemon admits the instance users: the service adds them to
  `nix.settings.allowed-users`. A server that sets no list of its own
  would lose NixOS's default `*` by that; it must set one (eval
  assertion). Found in the field on 2026-12-05: a server with
  `["root" "@wheel"]` dropped every client right after the handshake
  ("Nix daemon disconnected unexpectedly"); the VM suite's servers now
  set that list.
- A server of an untrusted instance keeps `nix.settings.sandbox = true`:
  `relaxed` would let a client's `__noChroot` build leave the sandbox
  (eval assertion).
- Two instances on one server need two ports (eval assertion).

## 6. Limits

| Limit | Status |
| --- | --- |
| The resource bound is per daemon, not per instance | built so; a daemon per instance is not built |
| `IOWeight` is not set | not probed |
| The CPU weight is proven as a setting, not as a measured share | built; `specs/evidence/2026-11-29/probe2-builder-tooling.md` RB-4 measured it on the prototype |
| A per-key source restriction (`from=`) is not offered | not built: the addresses of clients are not in the inventory |
| A client older than OpenSSH 6.5 has no common key exchange | by design: `curve25519` came in 6.5, `sntrup761x25519` in 8.5 |

## 7. Tests

VM suite `remote-builder` (`services/remote-builder/tests/vm/default.nix`):

| Ids | Clause | What |
| --- | --- | --- |
| B01, B02 | DP-B2 | Builds through two instances (one client of both names the instance per build; the second build is signed by instance `two`); three sshd with three host keys; the machine sshd holds no instance key |
| B03, B04 | DP-B2 | An instance key opens nothing on the machine sshd or on another instance; control: its own instance |
| B05, B06 | DP-B2 | No command, no forwarding; control: a build |
| B07, B08, B09 | DP-B4 | No password or keyboard login; a legacy key exchange, cipher and host key are refused; controls: the same client with its key and modern algorithms; every key line restricted, the unit sandboxed |
| B10, B11 | DP-B1 | A forged output path is refused and the other client receives the honest build; control: a trusted instance takes it; the server signs |
| B20, B21, B22 | DP-B3 | The slice; a build that eats memory is killed alone; an emulated system without `kvm` |

nix-unit, `services/remote-builder/tests/eval-tests.nix`:
`test_configClean`, `test_generatorsNamespacedByInstance`,
`test_ownSshdPerInstance`, `test_trust`, `test_trustLeaks`,
`test_sshdHardening`, `test_authorizedKeysRestricted`,
`test_authorizedKeysChecked`, `test_sshdSandbox`, `test_slice`,
`test_sliceAcrossInstances`,
`test_systemFeatures`, `test_aarch64ByBinfmt`, `test_buildMachines`,
`test_distributedBuilds`, `test_sshAlias`,
`test_clientGeneratorPerInstance`, `test_noKnownHostBeforeGeneration`.

## 8. The consumer's steps (external-systems/home)

In `home`'s own PR, after this service merges:

1. Bump the input. The instance keeps its name.
2. `clan vars generate` for the server (new `<instance>-signing-key`;
   the host key is reused as the instance's own) and nothing new for
   the clients.
3. Decide the trust mode (§5). home's PCs are one trust domain and
   build locally too, so home's instance is `trusted`: every PC is root
   on the builder's store, and the builder serves no other instance.
   Check after the deploy, as root on a PC:
   `nix store info --store ssh-ng://<instance>-<server>` says
   `Trusted: 1`. An `untrusted` instance would need
   `nix.settings.max-jobs = 0` on every PC: a locally built input
   blocks the offload, and Nix does not fall back (L5).
4. The CI key is off, and stays off on the trusted instance: a CI key
   there would be root on the store the PCs use. CI gets an
   `untrusted` instance of its own, on a machine of its own, with
   `ciKey.enabled` and `--max-jobs 0` (`README.md`, "CI"); or drop the
   CI use and delete `vars/shared/<instance>-ci`.
5. Deploy the server first, then the clients. The server's machine
   sshd gets its default host keys back: who pinned the old clan key
   for `ssh <server>` (deploy `known_hosts`, the owner's own) must
   accept the new one.
6. Set `resources.memoryMax` and `resources.cpuWeight` for the builder
   machine.
7. CI runners: the store URL gets the alias's port, user and host key
   (`README.md`, "CI").
