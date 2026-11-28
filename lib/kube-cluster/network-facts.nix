{
  config,
  lib,
  ...
}: let
  t = lib.types;
  schema = readOnly: let
    fact = type: default: description:
      lib.mkOption {
        inherit
          type
          default
          description
          readOnly
          ;
      };
    str = fact t.str "";
    strList = fact (t.listOf t.str) [];
    nullableStr = fact (t.nullOr t.str) null;
    nullableInt = fact (t.nullOr t.int) null;
    bool = fact t.bool false;
    attrs = fact (t.attrsOf t.anything) {};
    edge = t.submodule {
      options = {
        from = str "Source node or cluster name.";
        to = str "Destination node or cluster name.";
        kind = str "Declared relationship kind.";
      };
    };
    graph = fact (t.listOf edge) [];
    allocationPool = t.submodule {
      options = {
        name = str "Allocation pool purpose.";
        cidr = str "Allocation pool CIDR.";
      };
    };
    adjacency = t.submodule {
      options = {
        interface = str "Point-to-point WireGuard interface name.";
        remote = str "Remote machine name.";
        generator = strList "Shared public adjacency port, transfer4, and transfer6 allocation generators.";
        keyGenerator = str "The adjacency's key-pair generator (same name on both ends, each machine's own store; SPEC.md D77).";
        pskGenerator = str "The adjacency's preshared-key generator, shared by its two ends only (SPEC.md D77).";
        ipv4 = nullableStr "Local transfer IPv4 address.";
        ipv6 = nullableStr "Local transfer IPv6 address.";
        prefix4 = str "Transfer IPv4 prefix.";
        prefix6 = str "Transfer IPv6 prefix.";
        port = nullableInt "Local UDP listen port.";
        mtu = nullableInt "Derived WireGuard MTU.";
        timerProfile = str "Symmetric FRR stability profile for this adjacency.";
        endpoint = nullableStr "Remote public endpoint when declared; null means outbound-only or unknown.";
        allowedIPs = strList "WireGuard crypto ACL derived from the route policy.";
        sources = strList "The link contract's sources: what the peer may announce, and its transfer address.";
        destinations = strList "The link contract's destinations: what the peer is sent routes for, and this end's transfer address.";
      };
    };
    # D77: a transit tunnel, a link outside the fabric
    transitTunnel = t.submodule {
      options = {
        interface = str "The tunnel's WireGuard interface name.";
        remote = str "The machine at the other end.";
        owner = bool "Whether this machine is the owner (border.ownedPrefixes end) rather than the upstream end.";
        generator = strList "The tunnel's shared port generator.";
        keyGenerator = str "The tunnel's key-pair generator (same name on both ends).";
        pskGenerator = str "The tunnel's preshared-key generator, shared by its two ends only.";
        port = nullableInt "UDP listen port.";
        mtu = nullableInt "Derived WireGuard MTU.";
        endpoint = nullableStr "Remote endpoint when known; null dials out or waits.";
        allowedIPs = strList "WireGuard crypto ACL: 0/0 on the owner, the owner's prefixes on the upstream end.";
        owned = strList "The owner's prefixes the tunnel carries.";
        table = nullableInt "The owner's return policy table; null on the upstream end or without return.";
        priority = nullableInt "The owner's return rule priority; null on the upstream end or without return.";
      };
    };
    link = t.submodule {
      options = {
        kind = str "Physical, VLAN, bond, or bridge.";
        interface = nullableStr "Resolved interface name.";
        mtu = nullableInt "Declared effective MTU.";
        pathMtu = nullableInt "Declared path MTU towards peers through this link (N17).";
        addresses = strList "Declared static addresses; dynamic addresses are not invented.";
        dhcp4 = bool "Whether DHCPv4 is declared.";
        dhcp6 = bool "Whether DHCPv6 is declared.";
        ra = fact t.bool false "Whether IPv6 router advertisements are accepted (opt-in, specs/netif.md N48).";
        gateway4 = nullableStr "Declared IPv4 gateway.";
        gateway6 = nullableStr "Declared IPv6 gateway.";
        gatewayInMain = bool "Whether this link declares a main-table default route.";
        defaultRoute = attrs "Which families' main-table default route this link owns: { ipv4; ipv6; } (N21).";
        nameservers = strList "Declared DNS servers.";
        routes = fact (t.listOf t.attrs) [] "Declared static route objects.";
        prefixDelegation = attrs "Declared prefix-delegation intent; the prefix itself is a runtime fact.";
        routingPolicy = attrs "Declared underlay policy-routing intent.";
        trusted = bool "Whether the link is firewall-trusted.";
        zone = nullableStr "The link's zone label for router and gateway modules (N10).";
        endpoint = bool "Whether static addresses are exported as peer endpoints.";
      };
    };
  in {
    schemaVersion = fact t.ints.positive 2 "Network facts schema version.";
    forwarding = bool "Whether any declared service enables host packet forwarding.";
    forwardLinks = strList "Links (nft interface names; a trailing `*` is a wildcard) between which this machine forwards IPv6 by its owner's rules: a cluster's pod links, a fabric's links, a router's links. A CLAT host forwards IPv6 for its CLAT and for these links only (specs/design-gateway.md O7, I29); the CLAT's table `inet clat` reads it. A service that forwards IPv6 and does not set it is cut off on a CLAT host.";
    fabricInside = strList "Links, beside a fabric's own, whose hosts may reach the fabric's addresses and a cluster's pod and Service addresses through this machine (SPEC.md D73; routed-fabric's guard and the kube guard `inet kube-<instance>` read it). Set by the service that owns the link: the CLAT and NAT64 host links always, a router zone only with `fabric = true`.";
    node = {
      name = str "Clan machine identity.";
    };
    allocationPools = fact (t.attrsOf (t.listOf allocationPool)) {} "Allocation pools keyed by service/instance.";
    netif = lib.mkOption {
      type = t.attrsOf (
        t.submodule {
          options = {
            endpoint = nullableStr "Resolved deploy or fabric endpoint when declared.";
            mtu = nullableInt "Smallest declared underlay MTU in this instance.";
            pathMtu = nullableInt "Smallest declared path MTU in this instance; consumers prefer it over mtu (N17).";
            links = lib.mkOption {
              type = t.attrsOf link;
              default = {};
              inherit readOnly;
              description = "Declared underlay links keyed by logical name.";
            };
          };
        }
      );
      default = {};
      inherit readOnly;
      description = "Declared netif instances and their underlay attachments.";
    };
    fabric = lib.mkOption {
      type = t.attrsOf (
        t.submodule {
          options = {
            topology = str "Leaf or spine topology role.";
            access = str "Member, client, or admin route-consumption access.";
            forwarding = bool "Whether this node enables fabric or external packet forwarding.";
            asn = nullableInt "Deterministic private node ASN.";
            ipv4 = nullableStr "Stable fabric IPv4 address.";
            ipv6 = nullableStr "Stable fabric IPv6 address.";
            loopback = str "Stable-address dummy interface.";
            border = {
              enabled = bool "Whether external transit is declared.";
              ownedPrefixes = strList "Authorized external/fabric prefixes.";
              upstreamPeers = fact (t.listOf t.attrs) [] "Declared external BGP peers.";
              ndpInterfaces = strList "Interfaces with declared proxy-NDP intent.";
            };
            adjacencies = lib.mkOption {
              type = t.attrsOf adjacency;
              default = {};
              inherit readOnly;
              description = "Declared routed adjacencies keyed by remote machine.";
            };
            transit = lib.mkOption {
              type = t.attrsOf transitTunnel;
              default = {};
              inherit readOnly;
              description = "Transit tunnels keyed by the machine at the other end (SPEC.md D77).";
            };
          };
        }
      );
      default = {};
      inherit readOnly;
      description = "Declared routed-fabric memberships and adjacencies.";
    };
    clusters = lib.mkOption {
      type = t.attrsOf (
        t.submodule {
          options = {
            distro = str "k3s or rke2.";
            ciliumId = nullableInt "Resolved Cilium cluster identity.";
            podCIDRv4 = nullableStr "Declared IPv4 pod CIDR.";
            podCIDRv6 = nullableStr "Declared IPv6 pod CIDR.";
            serviceCIDRv4 = nullableStr "Declared IPv4 Service CIDR.";
            serviceCIDRv6 = nullableStr "Declared IPv6 Service CIDR.";
            clusterDNS = nullableStr "Declared cluster DNS address.";
            fabric = {
              service = nullableStr "Fabric service name.";
              instance = nullableStr "Fabric instance and trust-domain name.";
            };
            nodeIPAM = fact t.bool true "Whether classless LoadBalancer Services use Node IPAM.";
            pools = attrs "Declared pool scope, delivery, owner, blocks, and selectors.";
            meshPeers =
              fact (t.nullOr (
                t.listOf t.str
              ))
              null "Explicit symmetric mesh peers, or null for full peering.";
            controlDomain = {
              role = str "Standalone, hub, or spoke control-domain role.";
            };
            api = {
              endpoints = strList "Declared API transport endpoints.";
              mirror = nullableStr "Declared API mirror Service name when exported.";
            };
          };
        }
      );
      default = {};
      inherit readOnly;
      description = "Declared Kubernetes cluster and native datapath facts.";
    };
    graphs = {
      underlay = graph "Declared netif underlay edges.";
      fabric = graph "Declared routed-fabric adjacency edges.";
      clusterMesh = graph "Declared ClusterMesh peering edges.";
      controlDomain = graph "Declared GitOps control-domain edges.";
    };
  };
in {
  options.clan = {
    _networkFacts = schema false;
    networkFacts = lib.mkOption {
      type = t.submodule {options = schema false;};
      default = config.clan._networkFacts;
      readOnly = true;
      description = "Read-only, non-secret projection of declared build-time networking facts.";
    };
  };
}
