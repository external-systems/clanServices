# An eval fixture: a `node_transport` provider for the nix-unit tests of
# services that read a routed-fabric member's facts (edge, floating-ip).
# Role `node`: each machine exports its ipv4, ipv6, asn, endpoint and a
# fabric loopback `rflo` of the given MTU.
{
  _class = "clan.service";
  manifest = {
    name = "fake-transport";
    description = "Eval fixture: a node_transport provider";
    categories = ["System"];
    readme = "Eval fixture only.";
    exports = {
      inputs = [];
      out = ["node_transport"];
    };
  };
  roles.node = {
    description = "Fake transport node.";
    interface = {lib, ...}: {
      options = {
        ipv4 = lib.mkOption {type = lib.types.str;};
        ipv6 = lib.mkOption {type = lib.types.str;};
        asn = lib.mkOption {type = lib.types.nullOr lib.types.ints.u32;};
        endpoint = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
        };
        mtu = lib.mkOption {
          type = lib.types.ints.positive;
          default = 1420;
        };
      };
    };
    perInstance = {
      machine,
      roles,
      mkExports,
      ...
    }: let
      own = roles.node.machines.${machine.name}.settings;
    in {
      exports = mkExports {
        node_transport = {
          schemaVersion = 1;
          inherit (own) ipv4 ipv6 asn endpoint;
          interfaces.rflo = {inherit (own) mtu;};
          directRoutingDevice = "rflo";
        };
      };
    };
  };
}
