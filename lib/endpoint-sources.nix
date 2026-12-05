# Endpoint discovery from peer exports (D47/D51), one helper for netif
# and routed-fabric: the first non-empty `peer.hosts` value that a
# machine exports under one of the ordered `endpointSources` (a service
# and an instance). A host is a plain string or a public clan var.
{
  lib,
  clanLib,
}: let
  resolveHostValue = who: host:
    host.plain or (
      if host ? var
      then clanLib.getPublicValue (host.var // {default = "";})
      else throw "${who}: unsupported peer host value ${builtins.toJSON host}"
    );
in {
  # who: the error prefix (the service name). Returns the first host, or
  # null when no source exports one.
  endpointFromSources = {
    who,
    exports,
    sources,
    machineName,
  }: let
    hostsForSource = source: let
      matches = lib.attrValues (
        clanLib.selectExports (
          scope:
            scope.serviceName
            == source.service
            && scope.instanceName == source.instance
            && scope.machineName == machineName
        )
        exports
      );
    in
      lib.concatMap (value: value.peer.hosts or []) matches;
    values = lib.filter (value: value != "" && value != null) (
      map (host: lib.trim (resolveHostValue who host)) (lib.concatMap hostsForSource sources)
    );
  in
    if values == []
    then null
    else builtins.head values;
}
