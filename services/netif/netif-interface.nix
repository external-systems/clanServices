# Export interface `netif`: the resolved underlay facts one netif
# instance gives a machine (D53), and only what a consumer reads:
# routed-fabric (WireGuard MTU, DHCP, static addresses) and the kube
# services (a link's interface, zone, addresses and default route).
# Endpoints travel as `peer.hosts`, not here.
#
# Declared here and registered via `clan.exportInterfaces.netif` so every
# clan context (flake-module, eval tests, consumers) shares one schema.
# Every leaf has a safe default: the clan CLI deep-evaluates exports
# during `clan machines install/update`, and an undefined leaf would fail
# there with "accessed but has no value defined".
{lib, ...}: let
  inherit (lib) mkOption types;
in {
  options = {
    schemaVersion = mkOption {
      type = types.int;
      default = 1;
      description = "Schema version of this export; bumped on breaking changes.";
    };
    mtu = mkOption {
      type = types.nullOr types.int;
      default = null;
      description = ''
        Effective underlay MTU: the smallest resolved per-link MTU of
        this instance (null when no link sets an MTU). Consumers derive
        transport MTUs from it (WireGuard: underlay minus overhead).
      '';
    };
    pathMtu = mkOption {
      type = types.nullOr types.int;
      default = null;
      description = ''
        The smallest declared path MTU of this instance's links (null
        when no link declares one). Consumers prefer it over 'mtu'
        (specs/netif.md N17).
      '';
    };
    links = mkOption {
      type = types.attrsOf (
        types.submodule {
          options = {
            interface = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Resolved interface name (netdev name for vlan/bond/bridge).";
            };
            addresses = mkOption {
              type = types.listOf types.str;
              default = [];
              description = "Static addresses with prefix lengths (IPv4 then IPv6 as declared).";
            };
            dhcp4 = mkOption {
              type = types.bool;
              default = false;
              description = "DHCPv4 addressing mode.";
            };
            dhcp6 = mkOption {
              type = types.bool;
              default = false;
              description = "DHCPv6 addressing mode.";
            };
            mtu = mkOption {
              type = types.nullOr types.int;
              default = null;
              description = "The link's resolved MTU (its own, else the segment default); null when neither is set and the kernel's default holds.";
            };
            pathMtu = mkOption {
              type = types.nullOr types.int;
              default = null;
              description = "The link's declared path MTU (N17); null when none is declared.";
            };
            gatewayInMain = mkOption {
              type = types.bool;
              default = false;
              description = ''
                True when this link renders a default route into the main
                routing table (DHCP lease default, or a static gateway
                without policy routing). At most one link per machine has
                this set (D53).
              '';
            };
            zone = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "The link's zone label ('wan', 'lan', ...); netif gives it no meaning (N10).";
            };
          };
        }
      );
      default = {};
      description = "Resolved links keyed by their logical per-machine name.";
    };
  };
}
