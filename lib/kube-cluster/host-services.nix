# Host services and a cluster (specs/host-services.md; DP-K20, DP-K24):
# what the `host_service` exports of the fleet mean for ONE cluster.
#
#   scrapers   machines that read this cluster: their fabric addresses,
#              the node ports and the pod ports they read
#   endpoints  what machines offer to this cluster's pods: name, port,
#              the machine's fabric addresses, and whether the machine
#              is a node of the cluster
{lib}: let
  exportsOf = clanLib: exports: machineName:
    builtins.attrValues (clanLib.selectExports (scope: scope.machineName == machineName) exports);
in {
  resolve = {
    clanLib,
    exports,
    clusterName,
    # the cluster's member names
    members,
  }: let
    addressOf = name: let
      found = builtins.filter (value: (value.node_transport or null) != null && (value.node_transport.ipv4 or null) != null) (exportsOf clanLib exports name);
    in
      if found == []
      then null
      else {
        inherit ((builtins.head found).node_transport) ipv4 ipv6;
      };
    hostServices = lib.sort (a: b: a.machine < b.machine) (
      lib.filter (entry: entry.host_service != null && entry.machine != "") (
        lib.mapAttrsToList (key: value: {
          machine = (clanLib.parseScope key).machineName;
          host_service = value.host_service or null;
        }) (clanLib.selectExports (_: true) exports)
      )
    );
    scrapers =
      map (entry: {
        inherit (entry) machine;
        inherit (entry.host_service.scrape) nodePorts podPorts;
        address = addressOf entry.machine;
        isNode = lib.elem entry.machine members;
      }) (
        builtins.filter (entry: lib.elem clusterName entry.host_service.scrape.clusters && (entry.host_service.scrape.nodePorts != [] || entry.host_service.scrape.podPorts != []))
        hostServices
      );
    endpoints =
      lib.concatMap (
        entry:
          lib.mapAttrsToList (name: endpoint: {
            inherit name;
            inherit (entry) machine;
            inherit (endpoint) port protocol kind;
            address = addressOf entry.machine;
            onNode = lib.elem entry.machine members;
          }) (lib.filterAttrs (_: endpoint: lib.elem clusterName endpoint.fromClusters) entry.host_service.endpoints)
      )
      hostServices;
  in {
    inherit scrapers endpoints;
    # the scrapers that read pods directly, as CIDRs: no node (a node's
    # host reaches every pod already, §6)
    podScrapers = lib.concatMap (scraper: lib.optionals (scraper.address != null) ["${scraper.address.ipv4}/32" "${scraper.address.ipv6}/128"]) (
      builtins.filter (scraper: scraper.podPorts != [] && !scraper.isNode) scrapers
    );
    podPorts = lib.unique (lib.concatMap (scraper: scraper.podPorts) (builtins.filter (scraper: !scraper.isNode) scrapers));
    # messages: an export from a machine with no fabric role (§1 rule 1)
    withoutFabric =
      map (scraper: "'${scraper.machine}' scrapes ${clusterName} and holds no routed-fabric role") (builtins.filter (scraper: scraper.address == null) scrapers)
      ++ map (endpoint: "'${endpoint.machine}' offers '${endpoint.name}' to ${clusterName} and holds no routed-fabric role") (builtins.filter (endpoint: endpoint.address == null) endpoints);
    # messages: two endpoints of one machine on one port, or two of one name
    duplicates = let
      keys = map (endpoint: "${endpoint.machine}:${endpoint.protocol}/${toString endpoint.port}") endpoints;
      names = map (endpoint: endpoint.name) endpoints;
      twice = values: lib.unique (builtins.filter (value: lib.count (other: other == value) values > 1) values);
    in
      map (key: "two host endpoints on ${key}") (twice keys)
      ++ map (name: "two host endpoints are named '${name}': the name is the namespace label clan.lol/to-${name}") (twice names);
  };

  # The TCP port ranges outside a list of ports, as Cilium port ranges.
  outsidePorts = ports: let
    sorted = lib.sort builtins.lessThan (lib.unique ports);
    gaps = lib.zipListsWith (low: high: {
      from = low + 1;
      to = high - 1;
    }) ([0] ++ sorted) (sorted ++ [65536]);
  in
    map (gap:
      {
        port = toString gap.from;
        protocol = "TCP";
      }
      // lib.optionalAttrs (gap.to > gap.from) {endPort = gap.to;}) (builtins.filter (gap: gap.to >= gap.from) gaps);
}
