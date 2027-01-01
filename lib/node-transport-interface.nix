# Export interface `node_transport`: the addresses a machine holds on a LAN
# it shares with others, for who reaches a service over it
# (specs/ingress.md §7.2). No service here writes it; the clan's tailnet is
# in `tailnet` and `private_network`.
{lib, ...}: let
  t = lib.types;
in {
  options = {
    schemaVersion = lib.mkOption {
      type = t.ints.positive;
      default = 1;
      description = "Schema version of this export (DP-E2).";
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
  };
}
