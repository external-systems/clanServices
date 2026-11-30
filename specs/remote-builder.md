# remote-builder: the current contract

The contract of the `remote-builder` service, as built in
`services/remote-builder/default.nix`. Decision D65 (`specs/decisions.md`).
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

Status of the whole file: `built`. nix-unit only
(`services/remote-builder/tests/eval-tests.nix`). There is no VM suite.

## 2. Options

Only the `server` role has options. The `client` role has none.

| Option | Default | Meaning |
| --- | --- | --- |
| `address` | `null` (the machine name) | Address or DNS name clients connect to |
| `systems` | `["x86_64-linux" "aarch64-linux"]` | Systems offered. Non-native ones run under binfmt (qemu-user) |
| `maxJobs` | `16` | Builds one client may run at once |
| `speedFactor` | `10` | Preference; the local machine counts 1 |
| `supportedFeatures` | `["benchmark" "big-parallel" "kvm" "nixos-test"]` | Features advertised and routed by |
| `ciKey.enabled` | `true` | Generate and authorize a shared CI key |
| `authorizedKeys` | `[]` | Extra public keys not managed by clan |

## 3. What a server gets

- `services.openssh` on, with a pinned host key from a clan var.
- `nix.sshServe`: protocol `ssh-ng`, `write = true`, `trusted = true`,
  user `nix-ssh` (no shell, no forwarding, forced `nix-daemon --stdio`).
- Authorized keys: every client's public key that exists, the CI key
  when enabled and generated, and `authorizedKeys`.
- `nix.settings`: `system-features` from the option, `max-jobs = auto`,
  `cores = 0`, `builders-use-substitutes`, `min-free` 20 GiB,
  `max-free` 100 GiB.
- Garbage collection weekly, older than 14 days (`mkDefault`).
- `boot.binfmt.emulatedSystems` for every offered system that is not
  the host's own.

## 4. What a client gets

- Its own key pair from a clan var, read by root's nix-daemon.
- `nix.distributedBuilds = true`, `builders-use-substitutes`.
- One `nix.buildMachines` entry per server: `ssh-ng`, user `nix-ssh`,
  the server's `systems`, `maxJobs`, `speedFactor`,
  `supportedFeatures`.
- One ssh `Host` block per server, named by the server's machine name:
  the real address, `ConnectTimeout 5`, `ConnectionAttempts 1`,
  `ServerAliveInterval 15`, `ServerAliveCountMax 3`. A dead builder
  fails fast and nix falls back.
- A known-hosts entry `<instance>-<server>` with the server's pinned
  host key, once that key exists.

## 5. Vars and trust

| Generator | Scope | Files |
| --- | --- | --- |
| `<instance>-host-key` | per server | `ssh_host_ed25519_key` (secret), `.pub` (public) |
| `<instance>-client` | per client | `id_ed25519` (secret, deployed), `.pub` (public) |
| `<instance>-ci` | shared | `id_ed25519` (secret, `deploy = false`), `.pub` (public) |

- Every generator and known-hosts entry carries the instance name
  (hard rule 5). An instance named `remote-builder` keeps the var names
  it had in external-systems/home.
- The CI private key is never deployed. The operator hands it to CI:
  `clan vars get <server> <instance>-ci/id_ed25519`.
- A client without a generated key is skipped on the server. A server
  without a generated host key gets no known-hosts entry on clients.

Trust, as built:

- `trusted = true` makes every authorized key store-root on the
  server. A client, the CI key or an `authorizedKeys` entry can put any
  path into the server's store.
- So a server trusts every client of its instance, and every client
  that uses a server's builds trusts every other client of it.
- The service opens no extra firewall port; it relies on openssh's.
- It does not restrict which network the server answers on.

## 6. Known gaps

| Gap | Status |
| --- | --- |
| The ssh `Host` alias is the server's machine name, not `<instance>-<server>`. Two instances that share a server write two `Host` blocks of one name; D65 says every alias carries the instance | built; differs from D65 |
| The alias shadows plain `ssh <server>` for root on a client (user `nix-ssh`, the builder key) | built |
| No VM suite | built, not proven |
| A redesign, together with the change in external-systems/home (H18, O8). Not started. Do not change the service before the owner schedules it | planned |

## 7. Tests

nix-unit, `services/remote-builder/tests/eval-tests.nix`:
`test_generatorsNamespacedByInstance`, `test_sshServe`,
`test_systemFeatures`, `test_aarch64ByBinfmt`, `test_buildMachine`,
`test_distributedBuilds`, `test_sshAliasFailsFast`,
`test_addressDefaultsToMachineName`, `test_clientGeneratorPerInstance`,
`test_noKnownHostBeforeGeneration`.
