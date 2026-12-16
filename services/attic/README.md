# attic

A Nix binary cache ([attic](https://github.com/zhaofengli/attic)) that
only the tailnet reaches, and the machines that pull from it. Contract:
`specs/attic.md` (D122). It pairs with the `headscale` service: the
server is a tailnet client tagged `tag:cache`, and CI runners join with
a key tagged `tag:ci`, which reaches the cache port and nothing else
(D121).

```nix
inventory.instances = {
  tailnet = {
    module.name = "headscale";
    module.input = "clanServices";
    roles.server.machines.builder.settings = {
      serverUrl = "https://hs.example.org";
      baseDomain = "tail.example.org";
    };
    # the server joins its own tailnet (no var), tagged for the CI rule
    roles.client.machines.builder.settings.tags = ["tag:cache"];
    roles.client.tags.pc = {};
  };
  cache = {
    module.name = "attic";
    module.input = "clanServices";
    roles.server.machines.builder.settings.url = "http://builder.tail.example.org:8080";
    roles.client.tags.pc = {};
  };
};
```

## Roles

| Role | Runs |
|---|---|
| `server` | atticd on `port` (8080), open on `tailscale0` only; the caches `public` and `private`, each signed with its own clan-var key; garbage collection after `retention` |
| `client` | nix substitutes from the server's caches, pins their keys, and reads a pull token for the private ones; `fallback` and a short `connect-timeout` when off the tailnet |

## Vars

| Generator | Machine | Holds |
|---|---|---|
| `attic-<instance>-server` | server | The token secret (RS256): `env` for atticd, `rs256` not deployed |
| `attic-<instance>-<cache>-key` | server | The cache's signing key; `key.pub` is public and the clients pin it |
| `attic-<instance>-tokens` | server, never deployed | One token per `tokens` entry: `ci-public`, `ci-private`, `pull-private` |
| `attic-<instance>-pull` | clients, shared, prompted | The pull token for the private caches |

After `clan vars generate <server>`, hand the tokens out:

```sh
clan vars get <server> attic-cache-tokens/pull-private | clan vars set <client> attic-cache-pull/token
clan vars get <server> attic-cache-tokens/ci-public   # each public repo's cache-push environment: ATTIC_PUSH_TOKEN
clan vars get <server> attic-cache-tokens/ci-private  # each private repo's cache-push environment: ATTIC_PUSH_TOKEN
clan vars get <server> attic-cache-tokens/pull-private  # org secret ATTIC_PULL_TOKEN (private repos)
```

The CI side (org variables, secrets, the `cache-push` environment) is
external-systems/pkgs `documentation/docs/ci.md`.
