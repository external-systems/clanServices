# Export interface `private_network`: a VPN a machine is in, for who
# reaches a service over it (specs/ingress.md §7.2; D223). A site and a
# fabric are in `node_transport`; this is for the others. One export is
# one network, named by the exporting instance. Every leaf has a
# default: the clan CLI deep-evaluates exports.
{lib, ...}: let
  inherit (lib) mkOption types;
  address = family:
    mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The machine's ${family} address on it. Null: none, or known at run time only.";
    };
in {
  options = {
    schemaVersion = mkOption {
      type = types.int;
      default = 1;
      description = "Schema version of this export.";
    };
    interface = mkOption {
      type = types.str;
      default = "";
      description = "The Linux interface. Empty: no such network.";
    };
    mtu = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = "The interface's MTU, if the service sets it.";
    };
    ipv4 = address "IPv4";
    ipv6 = address "IPv6";
    hostname = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "A name other members dial, for a network that gives its addresses at run time.";
    };
  };
}
