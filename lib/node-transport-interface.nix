{lib, ...}: let
  t = lib.types;
in {
  options = {
    schemaVersion = lib.mkOption {
      type = t.ints.positive;
      default = 1;
      description = "Schema version of this export. Reset to 1 for the first frozen design (round 73, H9); bumped on a breaking change.";
    };
    ipv4 = lib.mkOption {
      type = t.nullOr t.str;
      default = null;
      description = "Stable dual-stack node IPv4 address on the transport.";
    };
    ipv6 = lib.mkOption {
      type = t.nullOr t.str;
      default = null;
      description = "Stable dual-stack node IPv6 address on the transport.";
    };
    service = lib.mkOption {
      type = t.nullOr t.str;
      default = null;
      description = "Transport service name used with instance for targeted allocation remedies.";
    };
    instance = lib.mkOption {
      type = t.nullOr t.str;
      default = null;
      description = "Transport instance (trust domain) name.";
    };
    asn = lib.mkOption {
      type = t.nullOr t.ints.u32;
      default = null;
      description = "Allocated host routing ASN for the local-router profile.";
    };
    endpoint = lib.mkOption {
      type = t.nullOr t.str;
      default = null;
      description = "Reachable transport endpoint (host and port) when one exists; null is outbound-only or unknown.";
    };
    port = lib.mkOption {
      type = t.nullOr t.port;
      default = null;
      description = "Base transport UDP port.";
    };
    interfaces = lib.mkOption {
      type = t.attrsOf (
        t.submodule {
          options = {
            mtu = lib.mkOption {
              type = t.ints.unsigned;
              default = 0;
              description = "Effective MTU of this datapath interface; zero is the deep-eval default and is rejected by consumers.";
            };
            outside = lib.mkOption {
              type = t.bool;
              default = false;
              description = "The link carries outside sources (a routed-fabric transit tunnel, SPEC.md D77): a Cilium device, never a trusted source of cluster traffic.";
            };
          };
        }
      );
      default = {};
      description = "Every datapath interface keyed by its actual Linux interface name, each with its MTU.";
    };
    access = lib.mkOption {
      type = lib.types.enum [
        "member"
        "client"
        "admin"
      ];
      default = "member";
      description = "What this member may reach over the transport (routed-fabric's access level, DP-F21). A cluster lets a Service name a `client` or an `admin` member as a source; a `member` never.";
    };
    insideRanges = lib.mkOption {
      type = t.listOf t.str;
      default = [];
      description = "Source ranges only this transport's links may carry (CIDRs, both families): its address pools. A consumer drops them on every other link (DP-S1).";
    };
    directRoutingDevice = lib.mkOption {
      type = t.str;
      default = "";
      description = "Exactly one direct-routing device, naming one of the exported interfaces; empty is the deep-eval default.";
    };
    native = {
      routeExchange = lib.mkOption {
        type = t.nullOr t.str;
        default = null;
        description = "Daemon-neutral route-exchange profile; the schema is open, while consumers reject profiles without a validated implementation.";
      };
    };
    internalLoadBalancer = lib.mkOption {
      type = t.bool;
      default = false;
      description = "Whether the transport exposes the internal LoadBalancer capability.";
    };
    nodePort = lib.mkOption {
      type = t.bool;
      default = false;
      description = "Whether the transport exposes the NodePort capability.";
    };
  };
}
