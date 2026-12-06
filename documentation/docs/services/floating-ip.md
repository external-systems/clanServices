# floating-ip

The floating address mover as a clan service. The design is
`specs/floating-ip.md`; the service code, its eval tests, the provider
contract test and the `floating-ip` suite live in `services/floating-ip/`.

Moves a provider's floating address to a healthy border, so a public
Service keeps one address when a node dies. Contract:
`specs/floating-ip.md`, clause DP-K22.

A floating address is an `edge` entry of kind `floating`
(`services/edge`). A candidate is a border of that edge instance and a
node of a cluster: the lock lives in the cluster.

```nix
inventory.instances.web-ip = {
  module.name = "floating-ip";
  roles.candidate = {
    settings = {
      entry = "web";
      addresses = ["203.0.113.10"];
      provider.kind = "hcloud";
    };
    machines.b1.settings.target = "<server id of b1>";
    machines.b2.settings.target = "<server id of b2>";
  };
};
```

`target` is account data: take it from the fleet's private values.

## What it does

| Rule | Meaning |
|---|---|
| Lock | Only the holder of the lock `floating-ip-<instance>` moves the address. Two holders cannot exist. The lock is a ConfigMap with a Lease's fields: a node's own identity may not write a Lease |
| Health | The node is Ready and a backend announces the entry to this border |
| Debounce | A holder gives up after `releaseAfter` (10 s) of bad health; a candidate takes over after `healthyFor` (4 s) of good health |
| Fail static | The provider or the cluster does not answer: the address stays |
| The provider is the truth | The holder reads where the address points and moves it only when that differs |
| The entry follows | The border holds the entry (`edge-entry hold`, again every tick) while the provider points at it, and releases it when the lock says it points elsewhere. A failed move of one address keeps the entry while another address points here |
| Clocks | Every interval is measured on the machine's monotonic clock. A lock is expired when the candidate has seen no change of it for `lease.duration`: clock skew between machines moves nothing |

The decider needs no secret for the cluster: the node's own kubelet
identity may read and update exactly its instance's lock. The cluster's
bundle holds the lock and that right.

## Providers

`provider.kind`: `hcloud` (Hetzner Cloud floating IPs) or `hrobot`
(Hetzner Robot failover IPs). `provider.command` names any other
program with the same three commands (`holder <address>`,
`move <address> <target>`, `check`).

Credentials are a clan var of the instance, asked for once
(hcloud: `token`; hrobot: `user`, `password`). They reach the provider
as files (`$CREDENTIALS_DIRECTORY`), never as arguments.

Hetzner Robot takes 90 to 110 seconds to switch: set
`provider.timeout` above 110 there.

## Not provable in VMs

The real API calls. Run `floating-ip-hcloud check` and one move on real
machines.
