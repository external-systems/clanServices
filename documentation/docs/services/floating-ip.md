# floating-ip

The floating address mover as a clan service. The design is
`specs/floating-ip.md`; the service code, its eval tests, the provider
contract test and the `floating-ip` suite live in `services/floating-ip/`.

Moves a provider's floating address to a healthy entry, so a public
Service keeps one address when a machine dies. Contract:
`specs/floating-ip.md`, clause DP-K22.

The candidates are the `entry` machines of the cluster's `edge` instance
that are nodes too: the lock lives in the cluster. `entry` is the
cluster's name (D279).

```nix
inventory.instances.web-ip = {
  module.name = "floating-ip";
  roles.candidate = {
    settings = {
      entry = "k3s";
      provider.kind = "hcloud";
    };
    machines = { alpha = {}; beta = {}; };
  };
};
```

- The addresses are the cluster's public pools. One lock moves them all.
- The gateway to watch is the one of the uplink's default route, for
  each family. A machine without such a route is not healthy.

`target` is the provider's name for a machine. On Hetzner Cloud leave it
unset: the decider reads the server's own id from the metadata service
(`http://169.254.169.254/hetzner/v1/metadata/instance-id`) when it
starts, so no server id is written down (D103). It tries 5 times; when
no id comes it logs why and exits, systemd starts it again, and nothing
moves. A `target` that is set wins. Hetzner Robot (the server's main IP)
and an own `provider.command` need it (eval error when unset): it is
account data, take it from the fleet's private values.

## What it does

| Rule | Meaning |
|---|---|
| Lock | Only the holder of the lock `floating-ip-<instance>` moves the address. Two holders cannot exist. The lock is a ConfigMap with a Lease's fields: a node's own identity may not write a Lease |
| Health | The node is Ready, it is not drained, the gateway of the uplink's default route answers, and a node of the cluster announces the address to this entry. A drain (`bgp graceful-shutdown`) moves the address before the maintenance |
| Debounce | A holder gives up after `releaseAfter` (10 s) of bad health; a candidate takes over after `healthyFor` (4 s) of good health |
| Planned shutdown | The holder gives the address up at once and the shutdown waits until the next one has it, 45 s at most |
| Nobody is fit | The address stays, and `monitoring` alerts (`FloatingIpNoHolder`). No server is preferred: nothing moves back by itself |
| Fail static | The provider or the cluster does not answer: the address stays |
| The provider is the truth | The holder reads where the address points and moves it only when that differs |
| The entry follows | The machine holds the address (`edge-entry hold`, again every tick) while the provider points at it, and releases it when the lock says it points elsewhere. Before its own move it stages it (`edge-entry stage`), so the old entry keeps the answers until the provider confirms. A failed move of one address keeps it while another address points here |
| Recheck | One more read of the provider a timeout after each move: an older move that lands late is undone within a minute |
| Rate limit | Every provider call counts against the instance's hourly budget, split over the candidates; a fenced entry asks less and less often (up to every 15 minutes) |
| Clocks | Every interval is measured on the machine's monotonic clock. A lock is expired when the candidate has seen no change of it for `lease.duration`: clock skew between machines moves nothing |

The decider needs no secret for the cluster: the node's own kubelet
identity may read and update exactly its instance's lock. The cluster's
bundle holds the lock and that right.

The decider runs as a dynamic user with two capabilities
(`CAP_NET_ADMIN` for the routes of the entry, `CAP_NET_RAW` for the gateway probe)
in a systemd sandbox. The kubelet's files and the provider's
credentials are its unit credentials, readable by it alone. A new
kubelet certificate restarts it.

## Providers

`provider.kind`: `hcloud` (Hetzner Cloud floating IPs) or `hrobot`
(Hetzner Robot failover IPs). `provider.command` names any other
program with the same three commands (`holder <address>`,
`move <address> <target>`, `check`).

Credentials are a clan var of the instance, asked for once
(hcloud: `token`; hrobot: `user`, `password`). They reach the provider
as files (`$CREDENTIALS_DIRECTORY`), never as arguments.

Each kind has a record: `provider.timeout` (hcloud 30 s, hrobot 150 s;
Robot takes 90 to 110 seconds to switch, below 130 is an eval error),
`provider.readsPerHour` and `provider.movesPerHour` (the instance's
budget; hcloud 1200 and 120, hrobot 60 and 20). A Hetzner Cloud token
is project-wide: keep the floating IP and its candidates in a project
of their own.

`addresses` must lie in the cluster's public pools (eval error).

## Not provable in VMs

The real API calls. Run `floating-ip-hcloud check` and one move on real
machines.
