# mdmesh

[MDMesh](https://github.com/MDMesh-app/MDMesh), an Android device
manager, for tests and demos: upstream's signed container images behind
an [`ingress`](../ingress/README.md) instance. **No backups: the data is
disposable.** Contract: `specs/mdmesh.md` (D212).

```nix
inventory.instances = {
  front = {
    module = { name = "ingress"; input = "clanServices"; };
    roles.entry.machines.gate.settings = {
      acme.email = "admin@example.com";
      limits.timeouts.read = 1800;        # uploads of up to 500 MB
    };
    # only when MDMesh is on another machine than the entry
    roles.backend.machines.apps = {};
  };
  demo = {
    module = { name = "mdmesh"; input = "clanServices"; };
    roles.server.machines.apps.settings = {
      hostname = "mdm.example.com";
      ingress.instance = "front";         # or `tag`
    };
  };
};
```

One instance per machine. The entry is this machine, or other machines
in a `site` with it; not both.

## The first login

User `admin`. The password is generated and never deployed; the machine
gets its hash:

```
clan vars get apps mdmesh-demo/admin-password
```

MDMesh asks for a new one at the first login.

## Files for "Use a link"

`apks.directory` is served at `https://<hostname>/apks/<file>`, with no
listing. Anyone who knows a name can download it. Fill it from Nix:

```nix
environment.etc."mdmesh/apks/agent.apk".source = "${myApk}/agent.apk";
# apks.directory = "/etc/mdmesh/apks";
```

## On the machine

| What | How |
|---|---|
| The units | `podman-mdmesh-{postgres,server,supervisor,web}`, `mdmesh-seed`, `mdmesh-apks` |
| Start over | `mdmesh-reset --yes` deletes every device, user and file |
| Update | a new image and its SQL, in the service; the one-click updates are off |

Proven with podman (suite `mdmesh`). With docker as the
`oci-containers` backend it is not tested.
