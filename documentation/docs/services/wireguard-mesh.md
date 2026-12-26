# wireguard-mesh

A private network between hosts that share none, for services between
places. Hubs have a public address; peers dial out to them, and link
directly to the machines of their own LAN. No Kubernetes cluster runs
over it. The contract is `specs/wireguard-mesh.md` (D226, D227); the code,
unit tests and VM suite are in `services/wireguard-mesh/`.

```nix
inventory.instances.mesh = {
  module = { input = "clanServices"; name = "wireguard-mesh"; };
  roles = {
    hub.machines.gate.settings.endpoint = "198.51.100.1";
    peer.machines.nas = {};
  };
};
```

An `ingress` entry machine that is a hub reaches a backend on `nas` over
it, with nothing else to set: the backend's port opens for the entry
machine only.

Every option: [Options](../reference/options/wireguard-mesh.md).
