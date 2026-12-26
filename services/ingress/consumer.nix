# For a service that is fronted by an `ingress` instance
# (specs/ingress.md §7; D218): which machines front it, where their
# requests come from, and its port, open for them only. `wanted` is
# `{ instance; tag; network; }`, one of the first two null. The service
# exports `ingress_backend.opensPorts = true` and gives `firewall` its
# endpoints.
{
  clanLib,
  lib,
}: {
  exports,
  machine,
  wanted,
}: let
  networks = import ./networks.nix {inherit clanLib lib;};
  entryMachines = lib.unique (lib.concatLists (lib.mapAttrsToList (key: value: let
    e = value.ingress or {};
  in
    lib.optional ((wanted.instance != null && (e.instance or "") == wanted.instance) || (wanted.tag != null && lib.elem wanted.tag (e.tags or [])))
    (clanLib.parseScope key).machineName) (clanLib.selectExports (scope: scope.serviceName == "ingress") exports)));
  others = builtins.filter (name: name != machine.name) entryMachines;
in {
  inherit entryMachines others;
  # the addresses the other entry machines dial from
  proxies = lib.unique (lib.concatMap (name: let
      met = networks.between exports {
        from = name;
        to = machine.name;
        inherit (wanted) network;
      };
    in
      lib.optionals (met.own != null) (builtins.filter (address: address != null) [met.own.ipv4 met.own.ipv6]))
    others);
  # The NixOS settings of `networking`; `ports` are TCP.
  firewall = name: ports:
    (networks.opening {
      inherit exports name others;
      machine = machine.name;
      endpoints =
        map (port: {
          inherit port;
          inherit (wanted) network;
          address = null;
          protocol = "http";
        })
        ports;
    }).networking;
}
