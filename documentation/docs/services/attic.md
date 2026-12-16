# attic

A Nix binary cache for CI and the fleet (D122), reached only over the
tailnet of the [headscale](headscale.md) service. CI pulls what it built
before; only merge-queue runs push (external-systems/pkgs CI). The
contract is `specs/attic.md`; the code, eval tests and VM suite are in
`services/attic/`.

```nix
inventory.instances = {
  tailnet = {
    module = { input = "clanServices"; name = "headscale"; };
    roles.server.machines.builder.settings = {
      serverUrl = "https://hs.example.org";
      baseDomain = "tail.example.org";
    };
    roles.client.machines.builder.settings.tags = ["tag:cache"];
    roles.client.tags.pc = {};
  };
  cache = {
    module = { input = "clanServices"; name = "attic"; };
    roles.server.machines.builder.settings.url = "http://builder.tail.example.org:8080";
    roles.client.tags.pc = {};
  };
};
```

## How it fits

- **Network:** atticd on port 8080, open on `tailscale0` only. The
  server is a tailnet client tagged `tag:cache`; CI runners join with an
  ephemeral `tag:ci` key, which reaches that port and nothing else.
- **Caches:** `public` (public repositories; pull without a token) and
  `private` (a token to pull). Paths from cache.nixos.org are never
  stored. Objects unused for 30 days are collected.
- **Keys are clan vars:** the server's token secret, one signing key per
  cache (imported into attic, pinned by clients at evaluation), and the
  tokens: `ci-public`, `ci-private` and `pull-private`, never deployed.
- **Clients:** nix substitutes from the caches with a pull token from a
  shared prompted var; off the tailnet it falls back to building after a
  5-second timeout.

## Handing out the tokens

```sh
clan vars get <server> attic-<instance>-tokens/pull-private | clan vars set <client> attic-<instance>-pull/token
clan vars get <server> attic-<instance>-tokens/ci-public    # public repos: cache-push environment, ATTIC_PUSH_TOKEN
clan vars get <server> attic-<instance>-tokens/ci-private   # private repos: cache-push environment, ATTIC_PUSH_TOKEN
clan vars get <server> attic-<instance>-tokens/pull-private # org secret ATTIC_PULL_TOKEN
```

## Proof

VM suite `attic` (`vm-test attic --remote`): the server's own tagged
join, the CI tag reaches the cache port only, the port is closed off the
tailnet, a pull token cannot push, the private cache needs a token, a
client substitutes what CI pushed with the var's key, an ephemeral CI
node leaves.
