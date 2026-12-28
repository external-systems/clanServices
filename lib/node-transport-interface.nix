{lib, ...}: let
  t = lib.types;
in {
  options = {
    schemaVersion = lib.mkOption {
      type = t.ints.positive;
      default = 1;
      description = "Schema version of this export. Reset to 1 for the first frozen design (round 73, H9); bumped on a breaking change. 1: a routed-fabric member. 2: a machine of a site (`site` is set, specs/site.md §4.1).";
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
    asn = lib.mkOption {
      type = t.nullOr t.ints.u32;
      default = null;
      description = "Allocated host routing ASN for the local-router profile.";
    };
    endpoint = lib.mkOption {
      type = t.nullOr t.str;
      default = null;
      description = "The member's reachable underlay address (no port; edge dials its tunnels there); null is outbound-only or unknown.";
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
    site = lib.mkOption {
      type = t.nullOr (
        t.submodule {
          options = {
            kind = lib.mkOption {
              type = t.enum ["hcloud" "lan"];
              description = "The kind of the site (specs/site.md §2): how pod blocks are routed between its nodes.";
            };
            role = lib.mkOption {
              type = t.enum ["node" "host"];
              default = "node";
              description = "`node`: the machine is, or may become, a node of the site's cluster. `host`: it is on the site's network and is no node.";
            };
            prefix6 = lib.mkOption {
              type = t.nullOr t.str;
              default = null;
              description = "Kind `hcloud`: the node's routed /64. null on a `lan` site.";
            };
            nodeLink6 = lib.mkOption {
              type = t.nullOr (t.submodule {
                options = {
                  name = lib.mkOption {
                    type = t.str;
                    description = "The link's Linux name; it is in `interfaces` with its MTU.";
                  };
                  port = lib.mkOption {
                    type = t.port;
                    description = "The UDP port the link listens on, on the node's IPv4 address, for the other nodes only.";
                  };
                  ranges = lib.mkOption {
                    type = t.listOf t.str;
                    description = "What lies behind the link: the other nodes' IPv6 addresses and pod blocks.";
                  };
                };
              });
              default = null;
              description = "Kind `hcloud`: the WireGuard link that carries IPv6 between the nodes over the private network (specs/site.md §4.3, D260). No public link and no Cilium device. null on a `lan` site, on a host and on a site's only node.";
            };
            gatewayLinks = lib.mkOption {
              type = t.listOf t.str;
              default = [];
              description = "The links of this machine to other sites (specs/site.md §5), by their Linux names: each is in `interfaces` with its MTU, is no public link and no Cilium device. Empty on a machine that is no gateway.";
            };
            remote = {
              nodes = lib.mkOption {
                type = t.listOf t.str;
                default = [];
                description = "The IPv4 addresses (/32) of the machines of the sites this site is linked to. A pod keeps its own address toward them; they are true only where the site's gateway hands them on.";
              };
              pods = lib.mkOption {
                type = t.listOf t.str;
                default = [];
                description = "The IPv4 pod ranges of the clusters of the linked sites: the cluster's mesh peers (D132).";
              };
            };
          };
        }
      );
      default = null;
      description = "Schema version 2 only: the site this machine is in (specs/site.md). null for a routed-fabric member.";
    };
    directRoutingDevice = lib.mkOption {
      type = t.str;
      default = "";
      description = "Exactly one direct-routing device, naming one of the exported interfaces; empty is the deep-eval default.";
    };
  };
}
