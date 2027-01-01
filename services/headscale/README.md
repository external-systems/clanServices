# headscale

Self-hosted Tailscale: Headscale serving its own TLS (or behind the
machine's nginx, `tls.mode = "nginx"`, or an `ingress` instance,
`tls.mode = "ingress"`), and Tailscale clients. A client may be a subnet router into guard groups it
names (the fabric), so an admin reaches fabric-only services (Grafana,
the kube API) from anywhere without SSH tunnels. Contract:
`specs/headscale.md` (D102).

```nix
inventory.instances.tailnet = {
  module.name = "headscale";
  module.input = "clanServices";
  roles.server.machines.s0.settings = {
    serverUrl = "https://hs.infra.example.org";
    baseDomain = "tail.infra.example.org";
    users = ["home"];                       # another clan's clients
  };
  roles.client.machines.s0.settings = {
    advertiseRoutes = ["fd00:100::/56"];    # the fabric's addresses
    forwardTo = ["fabric"];                 # routed-fabric's guard group
  };
};

# another clan (home): client-only, its own key of user `home`
inventory.instances.tailnet = {
  module.name = "headscale";
  module.input = "clanServices";
  roles.client.machines.kamrui-h1.settings = {
    loginServer = "https://hs.infra.example.org";
    acceptRoutes = true;
  };
};
```

## Roles

| Role | Runs |
|---|---|
| `server` | Headscale on `port` (443) with TLS from Let's Encrypt (TLS-ALPN-01) or files, or on loopback behind the machine's nginx (`nginx` mode), its DERP relay and STUN (3478/udp), MagicDNS, the generated policy; creates the instance's users |
| `client` | tailscaled, logged in with the instance's pre-auth key (`headscale-<instance>-authkey`, a shared clan var with a prompt); optionally a subnet router |

At most one server per instance; one server and one client instance per
machine.

## Sharing 443 with other sites (`nginx` mode)

Headscale's own TLS takes 443 on every address. To serve other sites
on the same machine, let nginx terminate TLS:

```nix
roles.server.machines.s0.settings.tls.mode = "nginx";
# on the machine: Let's Encrypt for nginx's certificates (HTTP-01 on 80)
security.acme = {
  acceptTerms = true;
  defaults.email = "admin@example.org";
};
```

Headscale then listens on `127.0.0.1:8085` (`tls.backendPort`), nginx
serves `serverUrl`'s host on 80 and 443 and any other virtual host the
machine adds. STUN stays on 3478/udp, served by Headscale. The
per-source limit on 443 (`connLimit`) then covers every site there.

## Behind the `ingress` service (`ingress` mode)

An `ingress` instance serves the hostname, on this machine or another:

```nix
roles.server.machines.s0.settings.tls = {
  mode = "ingress";
  ingress = {
    instance = "front";              # or `tag`
    # only when the entry is another machine: a proxy cannot carry STUN
    stun.ipv4 = "203.0.113.10";      # s0's own public address
  };
};
```

With the entry on another machine, `s0` opens 8085 for it and nobody
else, on the network both are in (a `site`, a fabric or a VPN;
`tls.ingress.network` names one).

The hostname's DNS points at the entry machine; 3478/udp must reach
`s0` itself.

## People

Put people in groups; their devices reach what the groups say:

```nix
roles.server.machines.s0.settings = {
  people = {
    super-admin = { users = ["ann"]; reach = ["*"]; };
    developer = { users = ["dan"]; reach = ["machines:22"]; };
  };
  # one of these machines, whichever is connected
  names.kube-prod = ["node-0" "node-1" "node-2"];
};
```

- A device joins with a key of its person, made on the server:
  `headscale auth keys create dan --expiry 1h`.
- **Before you turn it on:** a device that joined as the instance's user
  reaches nothing after the deploy. Make the person first
  (`headscale users create ann`), then on the device `tailscale logout` and
  `tailscale login --login-server <serverUrl> --auth-key file:<path>` with
  their key.
- A cluster lets a group in with `network.people` and gives developers a
  certificate with `developers` (`specs/kube.md` §9.5).

## Keys

Make a reusable key once on the server and keep it in 1Password:

```sh
headscale auth keys create <instance> --reusable --expiry 8760h   # a node of the instance's user
headscale auth keys create tag:<name> --reusable --expiry 8760h   # a tagged node
```

Then fill the shared var from 1Password on a branch:
`op read 'op://<vault>/<item>/credential' | clan vars set <client> headscale-<instance>-authkey/authkey`.

## Backups

Every machine's address is in the server's database. The server declares
it as clan state, and **nothing is backed up until you turn a provider
on**. With clan-core's `borgbackup`:

```nix
inventory.instances.borgbackup = {
  module.name = "borgbackup";
  module.input = "clan-core";
  roles.client.machines.s0.settings.destinations.storagebox = {
    repo = "user@host:/./borgbackup";
    rsh = "ssh -p 23 -i /run/secrets/vars/borgbackup/borgbackup.ssh";
  };
};
```

`clan backups create|list|restore` then cover it.

## The clan network

The tailnet is also a clan network (D147): `clan ssh` and `clan machines
update` reach a client at its MagicDNS name (`<machine>.<baseDomain>`)
before clan-core's `internet` service and before
`clan.core.networking.targetHost`.

- Leave `inventory.machines.<m>.deploy.targetHost` unset: the clan CLI
  uses it before any network.
- Keep the underlay address in `clan.core.networking.targetHost`: the
  CLI falls back to it when the tailnet does not answer.
- `clanNetwork.user` and `clanNetwork.port` set the SSH user and port;
  `clanNetwork.enable = false` keeps a machine out of the network.
- A client-only instance has no server to take the domain from: set
  `clanNetwork.domain`.

## Policy

Default: every node reaches every node (the keys are the gate), and the
routes the instance's clients advertise are approved for nodes of the
instance's user only. Set `policy` to replace it.
