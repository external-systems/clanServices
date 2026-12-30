# Clan repos

What every clan repo (home, the infra clans) shares, so a repo holds
only its own machines, intent and values.

| Piece | Gives | Who imports it |
|---|---|---|
| `clanServices.flakeModules.default` | the services' export interfaces and fleet checks; `packages.clan-cli` at the repo's `clan-core`; `checks.clan-core-pin`; `checks.machine-<name>` with `org.clan.machineChecks = true` | every clan repo |
| `clanServices.flakeModules.infra-clan` | the clan from the fleet and facts: `clan.meta.name`, every machine with its tags and deploy address, the provider's NixOS module; brings `flakeModules.default` | infra clans |
| `org-pkgs.nixosModules.hcloud-machine` | a Hetzner Cloud machine that booted the org image: the image's disk, boot and metadata module, flakes on | given by `infra-clan` to every `provider = "hcloud"` machine |
| `clanServices/devenv/clan` | the `clan` and `deploy` scripts, the clan-cli build and completion, the admin key copies, `clan vars check` as part of `check` (and so of the `pre-push` hook) | every clan repo (`devenv.yaml`) |

They live here because this repo pins clan-core: `deploy` and `clan-cli`
follow its CLI and its exports.

## A clan repo's inputs

```nix
# flake.nix
clan-core.follows = "clanServices/clan-core";
clanServices = {
  url = "github:external-systems/clanServices";
  inputs.org-pkgs.follows = "org-pkgs";
};

imports = [
  inputs.org-pkgs.flakeModules.default
  inputs.clan-core.flakeModules.default
  inputs.clanServices.flakeModules.default
];
```

```yaml
# devenv.yaml; `sync-locks` writes the revision flake.lock holds
inputs:
  clanServices:
    url: github:external-systems/clanServices
    flake: false
imports:
  - org-pkgs/devenv
  - clanServices/devenv/clan
```

After `nix flake update clanServices`, run `sync-locks` in the same
commit: `checks.lock-sync` fails when the shell's revision differs.

## An infra clan's flake

```nix
# flake.nix
imports = [
  inputs.org-pkgs.flakeModules.default
  inputs.clanServices.flakeModules.infra-clan
  inputs.clan-core.flakeModules.default
  (inputs.import-tree ./flake-parts)
];
```

```nix
# flake-parts/infra.nix (with infra.fleet, infra.state, infra.stacks)
infra.adminKeys.prod = ../keys/prod.pub;   # per stack environment; or a list
infra.clan = {
  machineModules = [../modules/base.nix];  # optional: the repo's own base
};
org.clan.machineChecks = true;
```

The deploy address of a machine is `root@<ipv4, else [ipv6]>` from its
facts, with `IdentityFile=~/.cache/org-clan-keys/<sha256 of the key
file>.pub&IdentitiesOnly=yes&StrictHostKeyChecking=accept-new`. Every
clan command (`clan ssh`, `clan vars upload`, `clan machines update`)
and `deploy` read it, so they offer the one admin key. No address is
written by hand.

Every machine sets that same key as root's authorized key, from the
repo, at every deploy. The key a server gets from the provider at its
first boot is only how the first deploy gets in.

`infra.adminKeys.<environment>` (org-pkgs `flakeModules.terranix`) takes one file
or a list. The first is also the key the environment's stacks upload
for new servers, so tofu and the clan cannot disagree. Every machine
accepts all of them, the deploy addresses name the first. To change
the admin key without a lockout:

1. Add the new key file and list it second
   (`[../keys/prod.pub ../keys/prod-new.pub]`). Deploy every machine:
   the old key still gets in, the new one now does too.
2. Put the new key in the 1Password agent, list it first and drop the
   old one. Deploy every machine again.

The join is published as `flake.lib.infra`.

## The clan-core version

This repo holds the org's one clan-core pin, an exact revision in its
`flake.nix`, because its VM suites are what prove a bump. A clan repo
follows it.

To bump clan-core: change the revision here, run the VM
suites it affects, merge, then `nix flake update clanServices` and
`sync-locks` in each clan repo. `checks.clan-core-pin` fails when a
repo locks another clan-core than the one this repo's `flake.lock`
holds.

## Admin keys and the 1Password agent

- The admin key's private half lives in 1Password; its public half is
  `keys/<environment>.pub` in the repo (public by nature).
- The 1Password SSH agent offers keys only from the vaults its
  `~/.config/1Password/ssh/agent.toml` lists (home manages it); a vault
  of another account needs `account = "..."`. A key the agent does not
  hold looks like a hang: `Server accepts key`, then no prompt.
- The agent holds more keys than sshd's `MaxAuthTries` (6), so every
  connection names one key with `IdentitiesOnly`. ssh ignores a key
  file others can read, so `devenv/clan` copies each `keys/*.pub` to
  `~/.cache/org-clan-keys/<sha256>.pub` with mode 0600 on entry.
- By hand: `ssh -o IdentitiesOnly=yes -i ~/.cache/org-clan-keys/<sha256>.pub root@<address>`,
  or a `Host` block by name in home (never by address in a public repo).

## deploy

```sh
deploy boot <machine>...     # ping, build, vars upload, nixos-rebuild boot, reboot, check
deploy switch <machine>...   # ping, build, clan machines update (no reboot), check
```

The mode is always named: there is no default, so no reboot and no live
switch happens by accident. Tab completes the mode, then the machines
of the clan inventory that are not yet on the line (bash, in the devenv
shell; the first Tab after the flake or the fleet changed takes a few
seconds, the names are then kept in `.devenv/state/deploy-machines`).

First `clan vars check` for every machine named: a missing or stale var
stops the deploy before anything is built or changed. It needs no key.

Then per machine, one at a time, in the order given:

1. Is it online: `clan network ping <machine>`. When no clan network
   answers (or the machine is on none), SSH to its own deploy address
   (below). No answer there either stops the deploy before anything is
   built or changed for this machine. An offline machine takes about
   half a minute to be sure.
2. Build its system here (attic as cache). A failure stops before
   this machine changes. Machines are built one by one, not all first:
   the machines before it in the list already run the new system.
   `check` builds every machine (`org.clan.machineChecks`), so a build
   that fails for all shows before any deploy.
3. `boot`: `clan vars upload`, `nixos-rebuild boot` built here, reboot,
   wait for a new boot id. A machine that already booted this system is
   not rebooted again, so a deploy that stopped halfway can be run again
   with the same list. `switch`: `clan machines update
   --build-host localhost` (vars upload and switch).
4. Check `/run/current-system` is the system just built; otherwise stop
   before the next machine.

The address is found in the clan CLI's own order:

1. `inventory.machines.<m>.deploy.targetHost`, when set. It wins over
   every network, so a repo that wants its machines reached over a
   network leaves it unset.
2. The clan networks a service exports, highest priority first: the
   first peer of the machine that answers on SSH. The tailnet
   (clanServices `headscale`, priority 2500) comes before clan-core's
   `internet` (2000).
3. `clan.core.networking.targetHost` of the machine: the fallback on the
   underlay.

To check a machine by hand: `clan network ping <machine>`. Read its
words, not its exit code: it exits 0 for "not reachable" too.
`tailscale status` lists the whole tailnet at once, and
`clan ssh <machine>` proves the login.

Use `boot` for the first deploy of a machine that booted the org
image, the kernel, the boot loader, the network, and when in doubt;
`switch` for a service, a package or a setting. `deploy` refuses to
reboot the machine it runs on (`deploy switch` it, then reboot yourself).
Never `clan machines install` on a machine that booted the org image: it
formats the disk.
