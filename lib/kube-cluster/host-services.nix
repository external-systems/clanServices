# Host services and a cluster (specs/host-services.md; DP-K20, DP-K24):
# what the `host_service` exports of the fleet mean for ONE cluster.
#
#   scrapers   machines that read this cluster: their fabric addresses,
#              the host ports of the nodes they read (never a pod) and
#              whether they read the kubelet and API metrics (tier B)
#   endpoints  what machines offer to this cluster's pods: name, port,
#              protocol (tcp or udp),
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
    # it runs on the clan's tailnet: a scraper is known by its tag
    onTailnet ? false,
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
          inherit (clanLib.parseScope key) instanceName;
          machine = (clanLib.parseScope key).machineName;
          host_service = value.host_service or null;
        }) (clanLib.selectExports (_: true) exports)
      )
    );
    scrapers =
      map (entry: {
        inherit (entry) machine instanceName;
        inherit (entry.host_service.scrape) hostPorts;
        kubeMetrics = entry.host_service.scrape.kubeMetrics or false;
        tag = entry.host_service.scrape.tag or null;
        address = addressOf entry.machine;
      }) (
        builtins.filter (entry: lib.elem clusterName entry.host_service.scrape.clusters && (entry.host_service.scrape.hostPorts != [] || (entry.host_service.scrape.kubeMetrics or false)))
        hostServices
      );
    endpoints =
      lib.concatMap (
        entry:
          lib.mapAttrsToList (name: endpoint: {
            inherit name;
            inherit (entry) machine;
            inherit (endpoint) port;
            protocol = endpoint.protocol or "tcp";
            address =
              if (endpoint.address or null) != null
              then endpoint.address
              else addressOf entry.machine;
            onNode = lib.elem entry.machine members;
          }) (lib.filterAttrs (_: endpoint: lib.elem clusterName endpoint.fromClusters) entry.host_service.endpoints)
      )
      hostServices;
  in {
    inherit scrapers endpoints;
    # messages: an export from a machine the cluster's network does not
    # know (§1 rule 1)
    withoutFabric =
      map (scraper:
        if onTailnet
        then "'${scraper.machine}' scrapes ${clusterName}, which runs on the tailnet, and names no tag"
        else "'${scraper.machine}' scrapes ${clusterName} and holds no routed-fabric role") (builtins.filter (scraper:
          if onTailnet
          then scraper.tag == null
          else scraper.address == null)
        scrapers)
      ++ map (endpoint: "'${endpoint.machine}' offers '${endpoint.name}' to ${clusterName} and ${
        if onTailnet
        then "declares no address"
        else "holds no routed-fabric role"
      }") (builtins.filter (endpoint: endpoint.address == null) endpoints);
    # messages: two endpoints of one machine on one port, or two of one name
    duplicates = let
      keys = map (endpoint: "${endpoint.machine}:${endpoint.protocol}/${toString endpoint.port}") endpoints;
      names = map (endpoint: endpoint.name) endpoints;
      twice = values: lib.unique (builtins.filter (value: lib.count (other: other == value) values > 1) values);
    in
      map (key: "two host endpoints on ${key}") (twice keys)
      ++ map (name: "two host endpoints are named '${name}': the name is the namespace label clan.lol/to-${name}") (twice names);
  };
}
