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
      # `addresses` defaults to the entry's: one declaration
      provider.kind = "hcloud";
    };
    machines.b1 = {};
    machines.b2 = {};
  };
};
```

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
| Health | The node is Ready, it is not drained, the provider's gateway on the uplink answers, and a backend announces the entry to this border. A drain moves the address before the maintenance. On borders with the entry kind `local` (`edge`) no FRR runs for the entry: health is the node being Ready and the gateway answering, a drain (`bgp graceful-shutdown`) does not exist there, and whether the holder has a ready pod of the Service is not checked |
| Debounce | A holder gives up after `releaseAfter` (10 s) of bad health; a candidate takes over after `healthyFor` (4 s) of good health |
| Planned shutdown | The holder gives the address up at once and the shutdown waits until the next one has it, 45 s at most |
| Nobody is fit | The address stays, and `monitoring` alerts (`FloatingIpNoHolder`). No server is preferred: nothing moves back by itself |
| Fail static | The provider or the cluster does not answer: the address stays |
| The provider is the truth | The holder reads where the address points and moves it only when that differs |
| The entry follows | The border holds the entry (`edge-entry hold`, again every tick) while the provider points at it, and releases it when the lock says it points elsewhere. Before its own move it stages the entry (`edge-entry stage`: a longer AS path), so the old holder keeps the replies until the provider confirms. A failed move of one address keeps the entry while another address points here |
| Recheck | One more read of the provider a timeout after each move: an older move that lands late is undone within a minute |
| Rate limit | Every provider call counts against the instance's hourly budget, split over the candidates; a fenced border asks less and less often (up to every 15 minutes) |
| Clocks | Every interval is measured on the machine's monotonic clock. A lock is expired when the candidate has seen no change of it for `lease.duration`: clock skew between machines moves nothing |

The decider needs no secret for the cluster: the node's own kubelet
identity may read and update exactly its instance's lock. The cluster's
bundle holds the lock and that right.

The decider runs as a dynamic user with two capabilities
(`CAP_NET_ADMIN` for the anchor, `CAP_NET_RAW` for the gateway probe)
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

`addresses` must lie in the entry (eval error), and the fleet check
`edge-entry-public-pool` keeps the entry and the cluster's public pool
equal.

## The gateway of a cloud site

An instance may also move the gateway of a `site` of kind `hcloud`
(`gateway = "<site instance>"`), with an entry or alone. Its candidates
are the site's gateways. The holder of the Lease holds the site's links
to other sites, and the provider's routes for those sites' ranges point
at it:

```nix
gw = {
  module = { name = "floating-ip"; input = "clanServices"; };
  roles.candidate = {
    settings = {
      gateway = "cloud";
      provider.command = ["/run/current-system/sw/bin/my-provider"];
    };
    machines = {
      alpha.settings.target = "alpha";
      beta.settings.target = "beta";
    };
  };
};
```

- The ranges are moved like addresses: the provider program is asked
  `holder <range>` and `move <range> <target>`, where a range is a
  CIDR and the move is a route of the site's private network to that
  server. The service reads the ranges from the site; none is written
  here.
- Only a `provider.command` knows routes today. With `hcloud` or
  `hrobot` and a `gateway` the evaluation stops with a message.
- Without an `entry` the holder's health is its node being Ready.
- The design is `specs/site.md` §5.

## The addresses of an `ingress`

One entry machine outside the cluster serves, and the cluster's servers
are its cold standbys. They watch it, and move its addresses to one of
themselves when most of them agree that it is down:

```nix
front = {
  module = { name = "ingress"; input = "clanServices"; };
  roles.entry = {
    settings.addresses = {
      ipv4 = ["203.0.113.50"];
      ipv6 = ["2001:db8:f::50"];
    };
    machines = {
      gate = {};
      s1.settings.standby = true;
      s2.settings.standby = true;
      s3.settings.standby = true;
    };
  };
};
front-ip = {
  module = { name = "floating-ip"; input = "clanServices"; };
  roles = {
    # the provider's name for it (Hetzner Cloud: the server id)
    primary.machines.gate.settings.target = "110";
    candidate = {
      settings = {
        ingress = ["front"];
        provider.kind = "hcloud";
      };
      machines = { s1 = {}; s2 = {}; s3 = {}; };
    };
  };
};
```

- **The primary has no token and no mover.** Only the servers do.
- **Down** means: `quorum` of them (more than half) got no answer from
  its `/ping` for `primaryDownAfter` (6 s). A server that is cut off
  alone moves nothing.
- **Back** after `return.after` (10 minutes) of good health, or with
  `return.auto = false` only when asked.
- A standby that does not answer `serveGrace` (60 s) after it began to
  serve gives the addresses to the next one.
- While the cluster is down nothing moves, and the primary goes on.
- A move drops the connections that are open.

By hand, as root on any of the servers:

```sh
floating-ip-front-ip status    # who has it, and since when
floating-ip-front-ip standby   # move it away and keep it away (maintenance)
floating-ip-front-ip primary   # move it back now
```

The entry machine keeps its written addresses on an interface at all
times (`ingress` does not put them there). A standby gets them only
while it serves.

## Not provable in VMs

The real API calls. Run `floating-ip-hcloud check` and one move on real
machines.
