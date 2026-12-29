# mdmesh

[MDMesh](https://github.com/MDMesh-app/MDMesh), an Android device
manager, for tests and demos. No backups. It runs upstream's container
images; an `ingress` instance holds its hostname and certificate. The
contract is `specs/mdmesh.md` (D212); the code, unit tests and VM suite
are in `services/mdmesh/`.

```nix
inventory.instances = {
  front = {
    module = { input = "clanServices"; name = "ingress"; };
    roles.entry.machines.gate.settings = {
      acme.email = "admin@example.com";
      limits.timeouts.read = 1800;
    };
    roles.backend.machines.apps = {};
  };
  demo = {
    module = { input = "clanServices"; name = "mdmesh"; };
    roles.server.machines.apps.settings = {
      hostname = "mdm.example.com";
      ingress.instance = "front";
    };
  };
};
```

- **First login:** user `admin`, password from
  `clan vars get apps mdmesh-demo/admin-password`. The machine holds its
  hash only.
- **Uploads** take up to `uploadSeconds`; the `ingress` instance must
  allow it (`limits.timeouts.read`), or the evaluation fails.
- **`console.middlewares`** puts middlewares of the `ingress` instance, an
  address list for example, in front of the console and the admin API.
  Enrolled phones still reach the server from anywhere.
- **`apks.directory`** is served at `/apks/`, with no listing.
- **Start over:** `mdmesh-reset --yes` on the machine.

## Proof

VM suite `mdmesh` (`vm-test mdmesh --remote`): the entry on another
machine, the first login, the client's address, a slow upload, a quiet
device socket, the console closed to other addresses while a phone there
enrolls and downloads, a restart and a reset.
