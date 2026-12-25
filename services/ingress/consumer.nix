# For a service that is fronted by an `ingress` instance
# (specs/ingress.md §7): which machines front it, and where their
# requests come from. `wanted` is `{ instance; tag; }`, one of them null.
{
  clanLib,
  lib,
}: {
  exports,
  machine,
  wanted,
}: let
  entryMachines = lib.unique (lib.concatLists (lib.mapAttrsToList (key: value: let
    e = value.ingress or {};
  in
    lib.optional ((wanted.instance != null && (e.instance or "") == wanted.instance) || (wanted.tag != null && lib.elem wanted.tag (e.tags or [])))
    (clanLib.parseScope key).machineName) (clanLib.selectExports (scope: scope.serviceName == "ingress") exports)));
  others = builtins.filter (name: name != machine.name) entryMachines;
in {
  inherit entryMachines others;
  # the addresses the other entry machines dial from
  proxies = lib.unique (lib.concatMap (name:
      builtins.filter (address: address != null) (lib.concatMap (value: [(value.node_transport.ipv4 or null) (value.node_transport.ipv6 or null)])
        (lib.attrValues (clanLib.selectExports (scope: scope.machineName == name) exports))))
    others);
}
