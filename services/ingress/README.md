# ingress

The public front door on entry machines: one Traefik per instance, for
systemd services, containers and, later, Kubernetes clusters. The
design: `specs/ingress.md` (D182 to D212).

**In development: nothing runs yet.** The service checks its settings
and exports them. Traefik, certificates and the firewall come with step
3 of the build plan (`specs/ingress.md` §15); a cluster behind it with
step 8.

## Roles

| Role | Machines | What it does today |
|---|---|---|
| `entry` | the ones that take public traffic | resolves its addresses, collects its backends, refuses what cannot work |
| `backend` | any | names endpoints of a machine that no clan service exports |

## Example

```nix
inventory.instances.front = {
  module = { name = "ingress"; input = "clanServices"; };
  roles.entry.machines.gate.settings = {
    tags = ["public"];
    acme.email = "admin@example.com";
  };
  roles.backend.machines.gate.settings.endpoints.site = {
    hostnames = ["www.example.com"];
    port = 8080;
  };
};
```

## The export a service declares

Any clan service asks to be fronted with `ingress_backend`:

```nix
exports = mkExports {
  ingress_backend.endpoints.control = {
    hostnames = ["hs.example.com"];
    port = 8085;
    tag = "public";
  };
};
```

An endpoint with the same name on several machines is one backend with
several servers.
