# remote-builder: the current contract

The contract of the `remote-builder` service, as built in
`services/remote-builder/default.nix`. Decision D65 (`specs/decisions.md`);
clauses DP-B1 to DP-B3 of `specs/data-plane-contract.md`.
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
| `resources.cpuWeight` | `20` | CPU weight of the build slice |
| `resources.memoryMax` | `"80%"` | Memory limit of the build slice |
| `ciKey.enabled` | `false` | Generate and authorize a shared CI key |
| `authorizedKeys` | `[]` | Extra public keys not managed by clan |

## 3. What a server gets

- **An own sshd per instance** (DP-B2): unit
  `remote-builder-<instance>-sshd`, its own port, its own host key (a
  clan var), `AllowUsers rb-<instance>`, public keys only, `UsePAM no`,
  `ForceCommand nix-daemon --stdio`, no terminal, no forwarding. The
  authorized keys are `/etc/remote-builder/<instance>/authorized_keys`.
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
  instance would need a daemon per instance (not built).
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

- The CI private key is never deployed. The operator hands it to CI:
  `clan vars get <server> <instance>-ci/id_ed25519`.
- A client without a generated key is skipped on the server. A server
  without a generated host key gets no known-hosts entry on clients.

Trust:

- A trust domain is a machine: instances on one server share one store
  and one daemon.
- `untrusted` (default): a client cannot add a path the server does
  not trust, so it cannot change what another client receives. Cost:
  an input the client built itself is refused; such a client sets
  `nix.settings.max-jobs = 0`.
- `trusted`: every key of the instance is root on the server's store.
  A server of a trusted instance serves no other instance (eval
  assertion).
- A client's signing key is never put into the server's trusted keys:
  signing is trust.
- Two instances on one server need two ports (eval assertion).

## 6. Limits

| Limit | Status |
| --- | --- |
| The resource bound is per daemon, not per instance | built so; a daemon per instance is not built |
| `IOWeight` is not set | not probed |
| The CPU weight is proven as a setting, not as a measured share | built; `specs/evidence/2026-11-29/probe2-builder-tooling.md` RB-4 measured it on the prototype |

## 7. Tests

VM suite `remote-builder` (`services/remote-builder/tests/vm/default.nix`):

| Ids | Clause | What |
| --- | --- | --- |
| B01, B02 | DP-B2 | Builds through two instances; three sshd with three host keys; the machine sshd holds no instance key |
| B03, B04 | DP-B2 | An instance key opens nothing on the machine sshd or on another instance; control: its own instance |
| B05, B06 | DP-B2 | No command, no forwarding; control: a build |
| B10, B11 | DP-B1 | A forged output path is refused and the other client receives the honest build; control: a trusted instance takes it; the server signs |
| B20, B21, B22 | DP-B3 | The slice; a build that eats memory is killed alone; an emulated system without `kvm` |

nix-unit, `services/remote-builder/tests/eval-tests.nix`:
`test_configClean`, `test_generatorsNamespacedByInstance`,
`test_ownSshdPerInstance`, `test_trust`, `test_slice`,
`test_systemFeatures`, `test_aarch64ByBinfmt`, `test_buildMachines`,
`test_distributedBuilds`, `test_sshAlias`,
`test_clientGeneratorPerInstance`, `test_noKnownHostBeforeGeneration`.

## 8. The consumer's steps (external-systems/home)

In `home`'s own PR, after this service merges:

1. Bump the input. The instance keeps its name.
2. `clan vars generate` for the server (new `<instance>-signing-key`;
   the host key is reused as the instance's own) and nothing new for
   the clients.
3. Decide the trust mode. `untrusted` (default): set
   `nix.settings.max-jobs = 0` on the PCs, or accept that a locally
   built input blocks an offload. `trusted`: name it, and keep the
   server for that one instance.
4. The CI key is off: add an instance for CI with `ciKey.enabled`, or
   drop the CI use and delete `vars/shared/<instance>-ci`.
5. Deploy the server first, then the clients. The server's machine
   sshd gets its default host keys back: who pinned the old clan key
   for `ssh <server>` (deploy `known_hosts`, the owner's own) must
   accept the new one.
6. Set `resources.memoryMax` and `resources.cpuWeight` for the builder
   machine.
7. CI runners: the store URL gets the alias's port, user and host key.
