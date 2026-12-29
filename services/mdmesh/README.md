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
on one network with it (a `site`, a fabric or a VPN); not both.

## The first login

User `admin`. The password is generated and never deployed; the machine
gets its hash:

```
clan vars get apps mdmesh-demo/admin-password
```

MDMesh asks for a new one at the first login.

## The console for some addresses only

Enrolled phones must reach the server from anywhere; the console need not
be public. `console.middlewares` puts middlewares of the `ingress`
instance in front of the console, its sign-in and the whole admin API:

```nix
front.roles.entry.machines.gate.settings.middlewares.home.ipAllowList.sourceRange = [
  "198.51.100.7/32"
  "2001:db8:1::/56"       # both families: a browser picks one
];
demo.roles.server.machines.apps.settings.console.middlewares = ["home"];
```

- Open to all, as before: the devices' API and wake socket, `/files/`
  (hosted apps), the agent's APK and `/apks/`. Everything else is closed.
- Scripts that use the admin API must come from a listed address too.
- When your address changes you are out until the list is deployed again;
  a deploy goes over SSH, which this does not touch.
- A password instead: `logins.admin = {}` on the instance and
  `console.middlewares = ["admin"]`.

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
