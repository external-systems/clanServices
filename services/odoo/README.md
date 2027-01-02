# odoo

[Odoo](https://www.odoo.com) Community behind an
[`ingress`](../ingress/README.md) instance, which brings HTTPS, the
certificate and CrowdSec. One clan instance is one Odoo with its own
database: make as many as you like, on any machine. Contract:
`specs/odoo.md` (D316).

## Role

`server`: runs Odoo and its PostgreSQL database. One machine per
instance; a machine may run several instances.

## Example

```nix
inventory.instances = {
  front = {
    module = { name = "ingress"; input = "clanServices"; };
    roles.entry.machines.gate.settings.acme.email = "admin@example.com";
  };
  erp = {
    module = { name = "odoo"; input = "clanServices"; };
    roles.server.machines.apps.settings = {
      hostname = "erp.example.com";
      ingress.instance = "front";         # or `tag`
      modules = ["sale_management" "crm"];
    };
  };
  shop = {
    module = { name = "odoo"; input = "clanServices"; };
    roles.server.machines.apps.settings = {
      hostname = "shop.example.com";
      ingress.instance = "front";
      version = "19";
      port = 8071;                        # it takes 8072 too
    };
  };
};
```

The entry is this machine, or another client of the clan's `headscale`.
Then only the entry machine reaches Odoo's ports, by its tag. **A machine
that is in the tailnet already gets a new tag from you, once**, on the
Headscale server: `headscale nodes tags set <node> <all its tags> --force`.
Here `gate` needs `tag:ingress-entry-front` and `apps`
`tag:ingress-backend-apps`. Until then the site answers 502.

## The first login

The first start makes the database, which takes minutes. Then user
`admin`, with the password of the clan var; the machine has its hash only:

```
clan vars get apps odoo-erp/admin-password
```

Change it in Odoo if you like: it stays.

## Who gets in

- CrowdSec on the entry machine bans scanners, and who keeps guessing
  passwords at the sign-in page. An office behind one address counts as one
  client; `crowdsec.neverFor."erp.example.com"` on the entry exempts it.
- Programs sign in over RPC. CrowdSec cannot see those failures, so
  nobody is banned for them. Odoo slows an address down: ten guesses per
  worker, then one a minute. Ask your users for strong passwords or a
  second factor.
- For some people only: `middlewares = ["office"]`, a login or an address
  list of the `ingress` instance, in front of everything.

## On the machine

| What | How |
|---|---|
| The server | `systemctl status odoo-erp`, `journalctl -u odoo-erp` |
| Start over | `odoo-erp-reset --yes` deletes every record, user and file |
| The database | `sudo -u odoo-erp psql odoo-erp` |
| The files | `/var/lib/odoo-erp` |

- **Updates:** a new build of the same series updates every module at the
  next start. Another `version` is refused and nothing is changed: a
  database cannot move from 19 to 20 here.
- **Backups:** the database and the files are the clan state
  `odoo-<instance>`. Add a backup service, such as clan-core's
  `borgbackup`: this one makes none.
- **Metrics:** make the machine a `target` of `monitoring`. They come as
  `clan_odoo_*`, with the alert `OdooDown`.
- **Uploads** over a minute: `uploadSeconds`, and as much in the entry's
  `limits.timeouts.read`.
- **For tests:** `demoData = true; neutralize = true;`. Demo data has
  users with known passwords: never on a public site.
