# Your first fleet

One inventory, end to end: a host underlay with `netif`, a routed
fabric with two spines and three leaves, a k3s cluster with a private
and a public pool, an `edge` border that brings the public addresses in,
and the Services that use them. Every option below is a real option of
the services; the reference for each is its interface file, named in
each section.

## The fleet

| Machine | netif | routed-fabric | k3s | edge |
| --- | --- | --- | --- | --- |
| `spine-a`, `spine-b` | `underlay`, a static address | `spine` | none | none |
| `node-1` | `underlay` | `leaf` | `server`, `clusterInit` | `backend` |
| `node-2` | `underlay` | `leaf` | `agent` | `backend` |
| `laptop` | `home`, DHCP | `leaf`, `access = "admin"` | none | none |
| `border-1` | `underlay` | none | none | `border` |

The addresses are documentation ranges: the underlay is `192.0.2.0/24`
and `2001:db8:10::/64`, the provider routes the entry `203.0.113.16/28`
and `2001:db8:5::100/120` to `border-1`.

Each machine exists under `machines/<name>/` of your clan, as usual.

## The inventory

```nix
let
  # Cluster-level settings: equal on every member (an eval error otherwise),
  # so both roles take the same value.
  cluster = {
    network.fabric = "fabric"; # the routed-fabric instance below
    cilium.id = 1; # pinned: the fabric pool is then 172.16.1.0/24
    pools = {
      # A private pool: reached over the fabric only.
      internal = {
        blocks = ["172.20.0.0/24" "fd20::/120"];
        delivery = "shared-bgp";
      };
      # A public pool: reached from outside, through the edge entry `web`.
      web-public = {
        blocks = ["203.0.113.16/28" "2001:db8:5::100/120"];
        delivery = "shared-bgp";
        public = true;
      };
    };
  };
  fromNetif = [
    {
      service = "netif";
      instance = "underlay";
    }
  ];
in {
  instances = {
    # 1. The host underlay (services/netif). One link per machine here.
    underlay = {
      module.name = "netif";
      module.input = "self";
      roles.default = {
        settings = {
          gateway = {
            ipv4 = "192.0.2.1";
            ipv6 = "2001:db8:10::1";
          };
          nameservers = ["192.0.2.1"];
          targetHost = true; # deploy over the underlay, never the fabric
        };
        machines = {
          spine-a.settings.links.wan = {
            interface = "enp1s0";
            static = {
              ipv4 = ["192.0.2.11/24"];
              ipv6 = ["2001:db8:10::11/64"];
            };
            endpoint = true; # exported to routed-fabric as this machine's endpoint
          };
          spine-b.settings.links.wan = {
            interface = "enp1s0";
            static = {
              ipv4 = ["192.0.2.12/24"];
              ipv6 = ["2001:db8:10::12/64"];
            };
            endpoint = true;
          };
          node-1.settings.links.wan = {
            interface = "enp1s0";
            static = {
              ipv4 = ["192.0.2.21/24"];
              ipv6 = ["2001:db8:10::21/64"];
            };
            endpoint = true;
          };
          node-2.settings.links.wan = {
            interface = "enp1s0";
            static = {
              ipv4 = ["192.0.2.22/24"];
              ipv6 = ["2001:db8:10::22/64"];
            };
            endpoint = true;
          };
          # The border's uplink has a name of its own: an edge uplink is
          # never a Cilium device.
          border-1.settings.links.uplink = {
            interface = "enp2s0";
            static = {
              ipv4 = ["192.0.2.30/24"];
              ipv6 = ["2001:db8:10::30/64"];
            };
            endpoint = true;
          };
        };
      };
    };

    # The laptop's own network: DHCP and router advertisements.
    home = {
      module.name = "netif";
      module.input = "self";
      roles.default.machines.laptop.settings.links.lan = {
        interface = "enp0s31f6";
        dhcp.ipv4 = true;
        ra = true;
      };
    };

    # 2. The fabric (services/routed-fabric): spines relay, leaves never do.
    fabric = {
      module.name = "routed-fabric";
      module.input = "self";
      roles = {
        spine.settings = {
          endpointSources = fromNetif; # endpoint and MTU from netif
          loopback6Pool = "fd77::/64"; # member-uniform: lets the laptop pin its address
        };
        leaf.settings.loopback6Pool = "fd77::/64";
        spine.machines = {
          spine-a = {};
          spine-b = {};
        };
        leaf.machines = {
          node-1.settings.endpointSources = fromNetif;
          node-2.settings.endpointSources = fromNetif;
          # No endpoint: outbound only, it dials both spines.
          laptop.settings = {
            access = "admin"; # also routes to pods and ClusterIPs
            ipv4 = "198.18.0.50";
            ipv6 = "fd77::50";
          };
        };
      };
    };

    # 3. The cluster (services/k3s, options in lib/kube-cluster/).
    kube = {
      module.name = "k3s";
      module.input = "self";
      roles.server = {
        settings = cluster;
        machines.node-1.settings.clusterInit = true;
      };
      roles.agent = {
        settings = cluster;
        machines.node-2 = {};
      };
    };

    # 4. The edge (services/edge): the public way in.
    edge = {
      module.name = "edge";
      module.input = "self";
      roles.border.machines.border-1.settings = {
        uplink = "enp2s0";
        gateway4 = "192.0.2.1";
        gateway6 = "2001:db8:10::1";
        endpoint = "192.0.2.30"; # not a fabric member: the backends dial this
        entries.web = {
          kind = "routed"; # the provider routes it to this border
          addresses = ["203.0.113.16/28" "2001:db8:5::100/120"];
          allow = [
            {
              protocol = "tcp";
              ports = [80 443];
            }
          ];
        };
      };
      roles.backend.machines = {
        node-1 = {};
        node-2 = {};
      };
    };
  };
}
```

`module.input = "self"` names the flake that holds the services; in your
clan use its input name (for example `clanServices`).

## What each part does

**netif (`services/netif/default.nix`).** IfState renders each link and
reconciles it live. `endpoint = true` exports a link's static addresses,
so routed-fabric reads the endpoint and the MTU from one place
(`endpointSources`). `targetHost = true` keeps the deploy address on the
underlay, so a fabric change cannot lock a machine out. A network change
is one transaction: a generation whose gateways do not answer is rolled
back (see [Troubleshooting](../reference/troubleshooting.md#netif-rolled-back)).

**routed-fabric (`services/routed-fabric/default.nix`).** Every spine
pair and every leaf-to-spine pair gets its own WireGuard link, eBGP and
BFD. `access` says what a leaf is sent: `member` (fabric addresses),
`client` (plus the LoadBalancer addresses of fabric pools) or `admin`
(plus pod blocks and ClusterIPs). The laptop pins its fabric addresses
(`ipv4`, `ipv6`) so a Service can name it as a source.

**k3s (`lib/kube-cluster/cluster-interface.nix`, `node-interface.nix`).**
`network.fabric` is set here: the cluster takes its node addresses from
the fabric. (A cluster on one LAN names a [site](../services/site.md)
in `network.site` instead.) Cluster-level settings go on both roles. Two pools besides
the fabric pool (`kube-fabric`, derived, always there):

- `internal` is private: its addresses are announced over the fabric to
  the members that may reach them.
- `web-public` has `public = true`: the fabric carries no route to it;
  the edge border brings it in. A public pool must lie inside an edge
  entry (a fleet check), and only a Service in it may take any source
  range.

Budgets checked at evaluation: a cluster's private pools together (the
fabric pool included) hold at most 1024 addresses per family, and its
public pools at most 1024. Here: 512 and 512 private, 16 and 256 public.
A pool never gives out a CIDR's first or last address. No pool may hold
a node's own address.

The `clusterInit` server is the one writer of the bootstrap bundle:
Cilium, the pools, the guards. It applies it at its start, on a deploy
that changes it, and every 5 minutes. These objects stay Nix-owned: do
not manage them from GitOps (D43).

**edge (`services/edge/default.nix`).** The border holds the entry and
spreads each connection over every backend node with a ready backend
pod (ECMP). `allow` drops everything but TCP 80 and 443 on the border,
before a tunnel. `kind = "floating"` instead lets the `floating-ip`
service move the entry between several borders.

## The Services

A public Service names the public pool and takes any source:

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
`clan.lol/outside=allow` (on the pod or its namespace):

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

A private Service names `internal` and lists the sources it answers.
They must lie inside the cluster's allowed sources: the members, the
pods, the fabric's `client` and `admin` leaves, a router's fabric zones,
the mesh peers and `serviceSources.allowed`. Here: the laptop.

```yaml
apiVersion: v1
kind: Service
metadata:
  name: dashboard
  namespace: web
  labels:
    clan.lol/pool: internal
spec:
  type: LoadBalancer
  loadBalancerClass: io.cilium/bgp-control-plane
  ipFamilyPolicy: RequireDualStack
  ipFamilies: [IPv4, IPv6]
  loadBalancerSourceRanges: ["198.18.0.50/32", "fd77::50/128"]
  selector: {app: dashboard}
  ports:
    - {name: http, port: 80, targetPort: 8080}
```

A Service without ranges gets the pod CIDRs only. A NodePort Service and
`externalIPs` are refused.

## Deploy and check

1. `clan vars generate` for every machine (fabric keys and addresses,
   the cluster PKI, the edge keys).
2. Deploy every machine. `node-1` founds the cluster once the other
   members answer that they hold no cluster data.
3. Check:
    - the fabric: `vtysh -c 'show bgp summary'` on a spine, every
      session `Established`; `show bfd peers` up;
    - the cluster: `kubectl get nodes` (the admin kubeconfig is
      `/etc/rancher/k3s/admin-kubeconfig` on `node-1`);
    - the pools: `kubectl get ciliumloadbalancerippools`;
    - the Services: `kubectl -n web get svc` shows an address of each
      pool; from the laptop, `curl http://<dashboard address>/`; from
      outside, `curl http://<web address>/` (an address of the entry);
    - the guards: `systemctl status k3s-kube-guards` on a server runs
      clean every 5 minutes.

Anything else: [Troubleshooting](../reference/troubleshooting.md).

## Next

- [Day-2 GitOps](day-2-gitops.md): ingress, certificates, storage.
- [edge](../services/edge.md) and [floating-ip](../services/floating-ip.md):
  a floating entry over several borders.
- [Upgrades](upgrades.md): deploy the `clusterInit` server last.
