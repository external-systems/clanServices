{lib}: {
  adjacencyKey = instanceName: a: b: "${instanceName}:${
    lib.concatStringsSep ":" (
      lib.sort builtins.lessThan [
        a
        b
      ]
    )
  }";

  adjacencyName = key: "rf${builtins.substring 0 13 (builtins.hashString "sha256" key)}";

  # DP-F16 (T22): a fabric link's MTU is the underlay MTU minus 80, the
  # most WireGuard adds (IPv6 40, UDP 8, WireGuard 32). It was 96; the
  # 16 bytes go to the pods (`podMtu`).
  adjacencyMtu = underlayMtu: lib.max 1280 (underlayMtu - 80);

  # The pod MTU sits 16 bytes under the smallest link MTU: Cilium's BPF
  # host routing drops a packet from a pod that is within 10 bytes of
  # the link MTU (its FIB check; probe L: the real limit was 1394 at
  # 1404, with no ICMP error back). Never under the IPv6 minimum.
  podMtu = linkMtu: lib.max 1280 (linkMtu - 16);

  # DP-F5, R1: the LoadBalancer routes the fabric carries for one
  # cluster, per family. The kube service refuses fabric-delivered pools
  # that hold more addresses (assertions.nix), so LB-IPAM can never give
  # out more addresses than the fabric counted; the node's own Cilium
  # session is limited from the same number (frr.nix routeLimit).
  serviceRouteBudget = 1024;

  # The addresses of a block, capped at `cap` (an IPv6 /64 would
  # overflow an integer).
  blockSize = cap: prefix: let
    pow = n:
      if n == 0
      then 1
      else 2 * pow (n - 1);
    hostBits =
      (
        if lib.hasInfix ":" prefix
        then 128
        else 32
      )
      - lib.toInt (lib.last (lib.splitString "/" prefix));
  in
    if hostBits >= 30
    then cap + 1
    else lib.min (cap + 1) (pow hostBits);

  # DP-F5: the LoadBalancer routes a fabric session carries in one
  # family, counted per cluster: the addresses of each cluster's
  # fabric-delivered pools (`blocks`, one list per cluster) in its larger
  # family, at most `perCluster` for one cluster.
  serviceRoutes = perCluster: clusters: let
    pow = n:
      if n == 0
      then 1
      else 2 * pow (n - 1);
    # the addresses of a block, capped (an IPv6 /64 would overflow)
    size = prefix: let
      hostBits =
        (
          if lib.hasInfix ":" prefix
          then 128
          else 32
        )
        - lib.toInt (lib.last (lib.splitString "/" prefix));
    in
      if hostBits >= 30
      then perCluster
      else lib.min perCluster (pow hostBits);
    family = v6: blocks: lib.foldl' builtins.add 0 (map size (builtins.filter (block: lib.hasInfix ":" block == v6) blocks));
  in
    lib.foldl' builtins.add 0 (map (blocks: lib.min perCluster (lib.max (family false blocks) (family true blocks))) clusters);
}
