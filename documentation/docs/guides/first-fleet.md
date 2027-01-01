# Your first fleet

One inventory, end to end: the machines' links with `netif`, the clan's
tailnet with `headscale`, a k3s cluster on it, and an `edge` entry that
brings public addresses to its Services. Every option below is a real
option; the [option pages](../reference/options/index.md) list them all.

## The fleet

| Machine | `netif` | `headscale` | `k3s` | `edge` |
| --- | --- | --- | --- | --- |
| `head` | `uplink` | `server` | none | none |
| `node-1` | `uplink` | `client` | `server`, `clusterInit` | none |
| `node-2` | `uplink` | `client` | `agent` | none |
| `gate` | `uplink` | `client` | none | `entry` |

The addresses are documentation ranges. The provider delivers the public
addresses `203.0.113.16/28` and `2001:db8:5::100/120` to `gate`.

Each machine exists under `machines/<name>/` of your clan, as usual.
`head` is outside the cluster on purpose: the cluster needs the tailnet
before it can start.

## The inventory

```nix
let
  # Equal on every member (an evaluation error otherwise), so both roles
  # take the same value.
  cluster = {
    network.tailnet = "tailnet"; # the headscale instance below
    cilium.id = 1; # pinned: the pod blocks are then 10.1.0.0/16 and fd10:1::/56
    pools.web-public = {
      blocks = ["203.0.113.16/28" "2001:db8:5::100/120"];
      delivery = "shared-bgp";
      public = true;
    };
  };
  from = name: {
    inherit name;
    input = "clanServices";
  };
in {
  instances = {
    # 1. The links (services/netif). Every node names its uplink.
    uplink = {
      module = from "netif";
      roles.default = {
        settings = {
          gateway = {
            ipv4 = "192.0.2.1";
            ipv6 = "2001:db8:10::1";
          };
          nameservers = ["192.0.2.1"];
          targetHost = true; # deploy over this address when the tailnet is down
        };
        machines = let
          wan = n: {
            settings.links.wan = {
              interface = "enp1s0";
              static = {
                ipv4 = ["192.0.2.${toString n}/24"];
                ipv6 = ["2001:db8:10::${toString n}/64"];
              };
              endpoint = true; # the address `targetHost` uses
            };
          };
        in {
          head = wan 11;
          node-1 = wan 21;
          node-2 = wan 22;
          gate = wan 30;
        };
      };
    };

    # 2. The tailnet (services/headscale).
    tailnet = {
      module = from "headscale";
      roles = {
        server.machines.head.settings = {
          serverUrl = "https://hs.example.org"; # Let's Encrypt, on port 443
          baseDomain = "tail.example.org"; # MagicDNS
        };
        client.machines = {
          node-1 = {};
          node-2 = {};
          gate = {};
        };
      };
    };

    # 3. The cluster (services/k3s).
    k3s = {
      module = from "k3s";
      roles.server = {
        settings = cluster;
        machines.node-1.settings.clusterInit = true;
      };
      roles.agent = {
        settings = cluster;
        machines.node-2 = {};
      };
    };

    # 4. The public way in (services/edge).
    edge = {
      module = from "edge";
      roles.entry.machines.gate.settings = {
        cluster = "k3s"; # the cluster's instance
        uplink = "enp1s0"; # where the provider delivers the addresses
      };
    };
  };
}
```

`input` is the name of the flake input that holds the services.

## What each part does

**netif.** IfState renders each link and changes it live, as one
transaction: a generation whose gateways do not answer is rolled back (see
[Troubleshooting](../reference/troubleshooting.md#netif-rolled-back)).
Pods leave by the uplink, behind their node's address.

**headscale.** `head` runs the clan's Headscale. It hands out the
addresses and writes the policy from what the other services ask for.
Nothing in the inventory names a tailnet address.

**k3s.** The nodes find each other by tag and talk over the tailnet only.
The `clusterInit` server writes the bootstrap bundle: Cilium, the pools,
the guards. It applies it at its start, on a deploy that changes it, and
every 5 minutes. Do not manage these objects from GitOps (D43).

Two pools exist here. `k3s-fabric` is private and always there.
`web-public` is public: it needs an entry (a fleet check), and only a
Service in it may take any source range. A pool never gives out a CIDR's
first or last address, and a cluster's public pools hold at most 1024
addresses per family.

**edge.** The entry spreads each connection over every node with a ready
pod and keeps the client's address. It reads the addresses from the
cluster's public pools. A new node needs no deploy on it.

## A public Service

It names the pool and the sources it answers:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: web
  namespace: web
  labels:
    clan.lol/pool: web-public              # the pool (no label: no address)
spec:
  type: LoadBalancer
  loadBalancerClass: io.cilium/bgp-control-plane
  externalTrafficPolicy: Local             # admission sets and requires it
  ipFamilyPolicy: RequireDualStack
  ipFamilies: [IPv4, IPv6]
  loadBalancerSourceRanges: ["0.0.0.0/0", "::/0"]  # only a public pool allows this
  selector: {app: web}
  ports:
    - {name: http, port: 80, targetPort: 8080}
```

Its pods take traffic from outside only with the label
`clan.lol/outside=allow` (on the pod or its namespace), set before they
start:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: web}
spec:
  selector: {matchLabels: {app: web}}
  template:
    metadata:
      labels: {app: web, clan.lol/outside: allow}
    spec:
      containers:
        - {name: web, image: <your image>, ports: [{containerPort: 8080}]}
```

A Service without ranges gets the pod CIDRs only. A NodePort Service and
`externalIPs` are refused.

## Deploy and check

1. `clan vars generate` for every machine.
2. Deploy `head` first and point the DNS name `hs.example.org` at it.
3. Make a key per machine. They are tagged, so each needs its own: run
   `headscale-tailnet-key <machine>` on `head` and fill the var
   `headscale-tailnet-machine-authkey` of that machine.
4. Deploy the others. `node-1` founds the cluster.
5. Check:
    - the tailnet: `tailscale status` on a node shows the others;
    - the cluster: `kubectl get nodes` on `node-1` (the admin kubeconfig is
      `/etc/rancher/k3s/admin-kubeconfig`);
    - the entry: `vtysh -c 'show bgp summary'` on `gate` shows one session
      per node, and `edge-entry` the state of the addresses;
    - the Service: `kubectl -n web get svc`, then from outside
      `curl http://<its address>/`;
    - the guards: `systemctl status k3s-k3s-guards` on `node-1`.

Turn on a backup of Headscale's database before the first node joins: it
holds every machine's address, and etcd knows its members by address (see
[headscale](../services/headscale.md)).

Anything else: [Troubleshooting](../reference/troubleshooting.md).

## Next

- [Day-2 GitOps](day-2-gitops.md): ingress, certificates, storage.
- [edge](../services/edge.md) and [floating-ip](../services/floating-ip.md):
  two entries, and an address that moves between them.
- [Elastic workers](../services/k3s.md#elastic-workers): workers from one
  image, with no deploy on the others.
- [Upgrades](upgrades.md): deploy the `clusterInit` server last.
