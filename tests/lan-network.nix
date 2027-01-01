# A fixture of the VM suites: machines that reach each other on one LAN, at
# addresses known at evaluation. Role `host`: the static addresses of the
# machine's netif link `link`, exported as `node_transport`.
{clanLib}: {
  _class = "clan.service";
  manifest = {
    name = "lan-network";
    description = "Test fixture: a LAN's addresses";
    categories = ["Network"];
    readme = "Test fixture only.";
    exports = {
      inputs = ["netif"];
      out = ["node_transport"];
    };
  };
  roles.host = {
    description = "A machine on the LAN.";
    interface = {lib, ...}: {
      options.link = lib.mkOption {
        type = lib.types.str;
        description = "The netif link, by its logical name.";
      };
    };
    perInstance = {
      settings,
      machine,
      exports,
      mkExports,
      ...
    }: let
      links = builtins.concatMap (value: let
        found = value.netif.links or {};
      in
        if found ? ${settings.link}
        then [found.${settings.link}]
        else []) (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "netif" && scope.machineName == machine.name) exports));
      link = builtins.head links;
      address = v6: let
        ofFamily = builtins.filter (a: (builtins.match ".*:.*" a != null) == v6 && builtins.match "fe80:.*" a == null) link.addresses;
      in
        if ofFamily == []
        then null
        else builtins.head (builtins.split "/" (builtins.head ofFamily));
    in {
      exports = mkExports {
        node_transport = {
          ipv4 = address false;
          ipv6 = address true;
          interfaces.${link.interface}.mtu = 1500;
          directRoutingDevice = link.interface;
        };
      };
      nixosModule = {};
    };
  };
}
