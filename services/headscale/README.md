# headscale

Self-hosted Tailscale: Headscale serving its own TLS (no proxy), and
Tailscale clients. A client may be a subnet router into guard groups it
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
| `server` | Headscale on `port` (443) with TLS from Let's Encrypt (TLS-ALPN-01) or files, its DERP relay and STUN (3478/udp), MagicDNS, the generated policy; creates the instance's users |
| `client` | tailscaled, logged in with the instance's pre-auth key (`headscale-<instance>-authkey`, a shared clan var with a prompt); optionally a subnet router |

At most one server per instance; one server and one client instance per
machine.

## Keys

Make a reusable key once on the server and keep it in 1Password:

```sh
headscale users list                       # the id of the instance's user
headscale preauthkeys create --reusable --expiration 8760h --user <id>
```

Then fill the shared var from 1Password on a branch:
`op read 'op://<vault>/<item>/credential' | clan vars set <client> headscale-<instance>-authkey/authkey`.

## Policy

Default: every node reaches every node (the keys are the gate), and the
routes the instance's clients advertise are approved for nodes of the
instance's user only. Set `policy` to replace it.
